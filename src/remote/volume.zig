const std = @import("std");
const Allocator = std.mem.Allocator;
const RemoteStore = @import("remote_store.zig");
const Format = @import("format.zig");
const BlockTree = @import("block_tree.zig");
const Remote = @This();

pub const Block = @import("../engine/types.zig").Block;

pub const Config = struct {
    volume_id: u64,
    block_count: u64,
    owner_id: u64,
    max_unacked_bytes: usize = 16 * 1024 * 1024,
    max_inline_head_bytes: usize = 256 * 1024,
    compact_after_deltas: usize = 8,
    cache_bytes: ?usize = null,
    async_compaction: bool = true,

    fn treeConfig(self: Config, io: std.Io) BlockTree.Config {
        return .{
            .io = io,
            .cache_blocks = if (self.cache_bytes) |bytes| bytes / @sizeOf(Block) else null,
        };
    }
};

pub const Stats = struct {
    flushes: u64 = 0,
    batches: u64 = 0,
    compactions: u64 = 0,
    cold_start_gets: u64 = 0,
    reconciliations: u64 = 0,
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,
    cache_evictions: u64 = 0,
};

pub const Status = enum { active, recovery_required, fenced };

const ReadyBase = struct {
    base_seq: u64,
    base_ref: Format.Ref,
    superseded_deltas: usize,
    superseded_base: ?Format.Ref,
};

allocator: Allocator,
store: RemoteStore,
config: Config,
head: Format.Head,
head_etag: []u8 = &.{},
tree: BlockTree,
pending: std.ArrayList(Format.Entry) = .empty,
accepted_seq: u64 = 0,
durable_seq: u64 = 0,

mutex: std.Io.Mutex = .init,
changed: std.Io.Condition = .init,
uploading: bool = false,
worker: ?std.Io.Future(void) = null,
compacting: bool = false,
compaction_error: ?anyerror = null,
ready_base: ?ReadyBase = null,
cleaner: ?std.Io.Future(void) = null,
clean_queue: std.ArrayList(Format.Key) = .empty,
clean_head: usize = 0,
deleting: bool = false,
cleaner_stopping: bool = false,
stopping: bool = false,
abandoning: bool = false,
status: Status = .active,
stats: Stats = .{},

fn init(allocator: Allocator, store: RemoteStore, config: Config) !*Remote {
    if (config.block_count == 0 or config.compact_after_deltas == 0)
        return error.InvalidConfig;

    const self = try allocator.create(Remote);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .store = store,
        .config = config,
        .tree = try .init(allocator, config.block_count, config.treeConfig(store.io)),
        .head = undefined,
    };
    return self;
}

pub fn create(allocator: Allocator, store: RemoteStore, config: Config) !*Remote {
    const self = try init(allocator, store, config);
    errdefer self.abandon();

    self.head = .{
        .volume_id = config.volume_id,
        .block_count = config.block_count,
        .write_epoch = 1,
        .state = .occupied,
        .owner_id = config.owner_id,
        .logical_digest = self.logicalDigest(),
    };
    const bytes = try self.head.encode(allocator);
    defer allocator.free(bytes);

    self.head_etag = try store.putConditional(allocator, "head", bytes, .if_absent);
    return self;
}

pub fn open(allocator: Allocator, store: RemoteStore, config: Config) !*Remote {
    return acquire(allocator, store, config, false);
}

pub fn takeover(allocator: Allocator, store: RemoteStore, config: Config) !*Remote {
    return acquire(allocator, store, config, true);
}

fn acquire(allocator: Allocator, store: RemoteStore, config: Config, force: bool) !*Remote {
    const current = try store.getWithEtag(allocator, "head");
    defer current.deinit(allocator);

    var prior = try Format.Head.decode(allocator, current.data);
    defer prior.deinit(allocator);

    if (prior.volume_id != config.volume_id or prior.block_count != config.block_count) return error.VolumeMismatch;
    if (prior.state == .occupied and !force) return error.HeadOccupied;
    if (prior.write_epoch == std.math.maxInt(u64)) return error.EpochExhausted;

    const self = try init(allocator, store, config);
    errdefer self.abandon();

    self.head = prior;
    prior.deltas = &.{};
    self.head.state = .occupied;
    self.head.owner_id = config.owner_id;
    self.head.write_epoch += 1;

    const bytes = try self.head.encode(allocator);
    defer allocator.free(bytes);
    self.head_etag = try store.putConditional(allocator, "head", bytes, .{ .if_match = current.etag });

    self.stats.cold_start_gets = 1;
    try self.replay(&self.head, &self.tree, false);
    self.updateCacheStats();
    self.accepted_seq = self.head.commit_seq;
    self.durable_seq = self.head.commit_seq;
    return self;
}

fn required(self: *Remote, key: []const u8) !RemoteStore.Object {
    return self.store.getWithEtag(self.allocator, key) catch |err| switch (err) {
        error.ObjectNotFound => error.Corrupt,
        else => err,
    };
}

fn replay(self: *Remote, head: *const Format.Head, tree: *BlockTree, background: bool) !void {
    var epoch: u64 = 0;
    if (head.base_ref) |base| {
        if (!background) self.stats.cold_start_gets += 1;
        const object = try self.required(base.key.slice());
        defer object.deinit(self.allocator);
        epoch = try Format.applyBase(object.data, head, tree);
    }

    for (head.deltas) |*delta| {
        if (background) try self.checkCompaction();
        switch (delta.payload) {
            .inline_data => |bytes| epoch = try Format.applyDelta(bytes, head, delta, epoch, tree),
            .external => |ref| {
                if (!background) self.stats.cold_start_gets += 1;
                const object = try self.required(ref.key.slice());
                defer object.deinit(self.allocator);
                epoch = try Format.applyDelta(object.data, head, delta, epoch, tree);
            },
        }
    }

    if (epoch != head.commit_epoch or !std.mem.eql(u8, &tree.logicalDigest(), &head.logical_digest))
        return error.Corrupt;
}

fn compactionDue(deltas: []const Format.Delta, threshold: usize) bool {
    if (deltas.len < threshold) return false;
    if (deltas.len >= threshold *| 4) return true;

    var external: usize = 0;
    for (deltas) |delta| {
        if (delta.payload == .external) external += 1;
    }
    return external >= threshold;
}

fn startCompaction(self: *Remote) !void {
    if (!self.config.async_compaction or self.stopping or self.status != .active or
        self.compacting or self.ready_base != null) return;

    if (!compactionDue(self.head.deltas, self.config.compact_after_deltas)) return;

    self.joinWorker();
    const snapshot = try self.head.clone(self.allocator);
    errdefer snapshot.deinit(self.allocator);

    self.worker = try self.store.io.concurrent(compact, .{ self, snapshot });
    self.compacting = true;
    self.compaction_error = null;
}

fn checkCompaction(self: *Remote) !void {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    if (self.stopping or self.status != .active) return error.Canceled;
}

fn buildBase(self: *Remote, snapshot: *const Format.Head) !ReadyBase {
    try self.checkCompaction();
    var tree = try BlockTree.init(self.allocator, snapshot.block_count, self.config.treeConfig(self.store.io));
    defer tree.deinit();
    try self.replay(snapshot, &tree, true);

    try self.checkCompaction();
    const bytes = try Format.encodeBase(self.allocator, snapshot, &tree);
    defer self.allocator.free(bytes);

    const hash = Format.digest(bytes);
    const key = Format.Key.base(snapshot.commit_seq, hash);
    const ref = Format.Ref{ .key = key, .digest = hash, .byte_len = bytes.len };
    try self.checkCompaction();
    self.immutable(key.slice(), bytes) catch |err| switch (err) {
        error.ObjectAlreadyExists, error.OutcomeUnknown, error.RequestTimeout => {
            try self.checkCompaction();
            const existing = try self.required(key.slice());
            defer existing.deinit(self.allocator);
            try ref.verifyBytes(existing.data);
        },
        else => return err,
    };

    return .{
        .base_seq = snapshot.commit_seq,
        .base_ref = ref,
        .superseded_deltas = snapshot.deltas.len,
        .superseded_base = snapshot.base_ref,
    };
}

fn compact(self: *Remote, snapshot: Format.Head) void {
    const io = self.store.io;
    const result = self.buildBase(&snapshot);
    snapshot.deinit(self.allocator);

    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    if (result) |base| {
        if (!self.stopping and self.status == .active) {
            self.ready_base = base;
        } else if (!self.abandoning) {
            self.mutex.unlock(io);
            self.store.delete(base.base_ref.key.slice()) catch {};
            self.mutex.lockUncancelable(io);
        }
    } else |err| {
        if (err != error.Canceled) self.compaction_error = err;
    }
    self.compacting = false;
    self.changed.broadcast(io);
}

fn joinWorker(self: *Remote) void {
    if (self.worker) |*worker| worker.await(self.store.io);
    self.worker = null;
}

fn joinCleaner(self: *Remote) void {
    if (self.cleaner) |*cleaner| cleaner.await(self.store.io);
    self.cleaner = null;
}

fn stopWorker(self: *Remote, abandoning: bool) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    self.stopping = true;
    if (abandoning) self.abandoning = true;
    self.changed.broadcast(io);
    self.mutex.unlock(io);

    self.joinWorker();
}

fn stopCleaner(self: *Remote, abandoning: bool) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    self.cleaner_stopping = true;
    if (abandoning) self.abandoning = true;
    self.changed.broadcast(io);
    self.mutex.unlock(io);

    self.joinCleaner();
}

pub fn waitForCleanup(self: *Remote) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    while (self.clean_head < self.clean_queue.items.len or self.deleting) {
        if (self.abandoning or self.cleaner == null) break;
        self.changed.waitUncancelable(io, &self.mutex);
    }
}

fn cleanLoop(self: *Remote) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    while (true) {
        while (self.clean_head == self.clean_queue.items.len) {
            if (self.cleaner_stopping or self.abandoning) return;
            self.changed.waitUncancelable(io, &self.mutex);
        }
        if (self.abandoning) return;

        const key = self.clean_queue.items[self.clean_head];
        self.clean_head += 1;
        const remaining = self.clean_queue.items[self.clean_head..];
        if (self.clean_head >= remaining.len) {
            std.mem.copyForwards(Format.Key, self.clean_queue.items[0..remaining.len], remaining);
            self.clean_queue.shrinkRetainingCapacity(remaining.len);
            self.clean_head = 0;
        }
        self.deleting = true;
        self.mutex.unlock(io);

        self.store.delete(key.slice()) catch {};

        self.mutex.lockUncancelable(io);
        self.deleting = false;
        if (self.clean_head == self.clean_queue.items.len) self.changed.broadcast(io);
    }
}

fn deleteSuperseded(self: *Remote, replaced: ReadyBase) void {
    const io = self.store.io;
    if (self.config.async_compaction) self.mutex.lockUncancelable(io);
    defer if (self.config.async_compaction) self.mutex.unlock(io);

    if (self.abandoning or self.cleaner_stopping) return;

    if (replaced.superseded_base) |base| self.deleteObject(base.key);
    for (self.head.deltas[0..replaced.superseded_deltas]) |delta| {
        if (delta.payload == .external) self.deleteObject(delta.payload.external.key);
    }

    if (self.clean_head == self.clean_queue.items.len) return;
    if (self.cleaner == null) {
        self.cleaner = io.concurrent(cleanLoop, .{self}) catch null;
    }
    self.changed.broadcast(io);
}

fn deleteObject(self: *Remote, key: Format.Key) void {
    if (self.config.async_compaction) {
        self.clean_queue.append(self.allocator, key) catch {};
    } else {
        self.store.delete(key.slice()) catch {};
    }
}

pub fn abandon(self: *Remote) void {
    self.stopWorker(true);
    self.stopCleaner(true);
    self.destroy();
}

fn destroy(self: *Remote) void {
    self.allocator.free(self.head_etag);
    self.tree.deinit();
    self.pending.deinit(self.allocator);
    self.clean_queue.deinit(self.allocator);
    self.head.deinit(self.allocator);
    self.allocator.destroy(self);
}

pub fn close(self: *Remote) !void {
    defer self.destroy();
    defer self.stopCleaner(true);
    defer if (self.ready_base) |base| self.store.delete(base.base_ref.key.slice()) catch {};

    {
        defer self.stopWorker(false);
        if (self.status != .active) return;
        if (self.accepted_seq != self.durable_seq) _ = try self.flush();
    }

    if (self.ready_base != null) _ = try self.flushBatch(true);
    self.stopCleaner(false);

    var vacant = self.head;
    vacant.state = .vacant;
    vacant.owner_id = 0;

    const etag = try self.replaceHead(&vacant, null);
    self.allocator.free(etag);
}

pub fn logicalDigest(self: *Remote) Format.Digest {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    return self.tree.logicalDigest();
}

pub fn liveBlocks(self: *Remote) usize {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    return self.tree.liveCount();
}

pub fn residentBlocks(self: *Remote) usize {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    return self.tree.residentCount();
}

fn updateCacheStats(self: *Remote) void {
    self.stats.cache_hits = self.tree.cache_hits;
    self.stats.cache_misses = self.tree.cache_misses;
    self.stats.cache_evictions = self.tree.cache_evictions;
}

pub fn read(self: *Remote, block_id: u64, out: *Block) !void {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    if (block_id >= self.tree.block_count) return error.OutOfBounds;
    defer self.updateCacheStats();
    try self.tree.read(block_id, out);
}

pub fn write(self: *Remote, block_id: u64, data: *const Block) !u64 {
    return self.accept(block_id, data);
}

pub fn discard(self: *Remote, block_id: u64) !u64 {
    return self.accept(block_id, null);
}

fn checkAdmission(self: *const Remote) !void {
    switch (self.status) {
        .active => {},
        .fenced => return error.Fenced,
        .recovery_required => return error.RecoveryRequired,
    }
}

fn accept(self: *Remote, block_id: u64, data: ?*const Block) !u64 {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    try self.checkAdmission();
    if (block_id >= self.tree.block_count) return error.OutOfBounds;
    if (self.accepted_seq == std.math.maxInt(u64)) return error.SequenceExhausted;
    if (self.accepted_seq - self.durable_seq >= self.config.max_unacked_bytes / @sizeOf(Block))
        return error.UnackedLimitExceeded;

    try self.pending.ensureUnusedCapacity(self.allocator, 1);
    if (data) |block| {
        try self.tree.set(block_id, block);
    } else {
        self.tree.clear(block_id);
    }

    self.updateCacheStats();
    self.pending.appendAssumeCapacity(.{ .block_id = block_id, .data = if (data) |block| block.* else null });
    self.accepted_seq += 1;
    return self.accepted_seq;
}

pub fn flush(self: *Remote) !u64 {
    return self.flushBatch(false);
}

fn flushBatch(self: *Remote, swap_only: bool) !u64 {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    self.stats.flushes += 1;
    const target = self.accepted_seq;
    while (true) {
        while (self.uploading and target > self.durable_seq)
            self.changed.waitUncancelable(io, &self.mutex);

        try self.checkAdmission();
        if (swap_only) break;
        if (target <= self.durable_seq) return self.durable_seq;
        if (!self.config.async_compaction or self.ready_base != null) break;

        if (!compactionDue(self.head.deltas, self.config.compact_after_deltas *| 2)) break;
        if (self.compaction_error) |err| {
            self.compaction_error = null;
            return err;
        }
        try self.startCompaction();
        self.changed.waitUncancelable(io, &self.mutex);
    }

    const batch = try self.prepare(swap_only);
    defer if (batch.payload) |payload| self.allocator.free(payload);
    errdefer {
        for (batch.head.deltas[batch.retained..]) |delta| delta.deinit(self.allocator);
        self.allocator.free(batch.head.deltas);
    }

    self.ready_base = null;
    self.pending.clearRetainingCapacity();
    self.uploading = true;
    defer {
        self.uploading = false;
        self.changed.broadcast(io);
    }

    self.mutex.unlock(io);
    const result = self.publish(&batch);
    self.mutex.lockUncancelable(io);

    const etag = result catch |err| {
        self.status = if (err == error.Fenced) .fenced else .recovery_required;
        return err;
    };

    self.allocator.free(self.head_etag);
    const obsolete = self.head.deltas.len - batch.retained;
    for (self.head.deltas[0..obsolete]) |delta| delta.deinit(self.allocator);
    self.allocator.free(self.head.deltas);

    self.head = batch.head;
    self.head_etag = etag;
    self.durable_seq = self.head.commit_seq;
    self.status = .active;
    self.stats.batches += 1;
    if (batch.replaced != null) self.stats.compactions += 1;

    self.startCompaction() catch |err| {
        self.compaction_error = err;
    };
    return self.durable_seq;
}

const Batch = struct {
    head: Format.Head,
    retained: usize = 0,
    payload: ?[]u8 = null,
    key: Format.Key = .{},
    replaced: ?ReadyBase = null,
};

fn prepare(self: *Remote, swap_only: bool) !Batch {
    var batch = Batch{ .head = self.head, .replaced = self.ready_base };
    const head = &batch.head;
    head.commit_seq = self.accepted_seq;
    head.last_op_id = std.math.add(u64, head.last_op_id, 1) catch return error.SequenceExhausted;
    head.commit_epoch = head.write_epoch;
    head.logical_digest = self.tree.logicalDigest();
    head.deltas = &.{};

    var prior = self.head.deltas;
    if (batch.replaced) |base| {
        std.debug.assert(prior[base.superseded_deltas - 1].seq_end == base.base_seq);
        head.base_ref = base.base_ref;
        prior = prior[base.superseded_deltas..];
    }

    const deltas = try self.allocator.alloc(Format.Delta, prior.len + @as(usize, @intFromBool(!swap_only)));
    errdefer self.allocator.free(deltas);
    @memcpy(deltas[0..prior.len], prior);
    head.deltas = deltas;
    batch.retained = prior.len;
    if (swap_only) return batch;

    var remaining = self.config.max_inline_head_bytes;
    for (prior) |delta| {
        if (delta.payload == .inline_data) remaining -|= delta.payload.inline_data.len;
    }

    const bytes = try Format.encodeDelta(self.allocator, head, self.pending.items);
    const start = self.durable_seq + 1;
    const delta = &deltas[prior.len];
    delta.* = .{
        .seq_start = start,
        .seq_end = head.commit_seq,
        .payload = .{ .inline_data = bytes },
    };
    if (bytes.len > remaining) {
        const hash = Format.digest(bytes);
        batch.payload = bytes;
        batch.key = .delta(start, head.commit_seq, hash);
        delta.payload = .{ .external = .{ .key = batch.key, .digest = hash, .byte_len = bytes.len } };
    }

    if (!self.config.async_compaction and compactionDue(deltas, self.config.compact_after_deltas)) {
        defer self.allocator.free(bytes);
        const base = try Format.encodeBase(self.allocator, head, &self.tree);
        self.allocator.free(deltas);
        head.deltas = &.{};
        batch.retained = 0;

        const hash = Format.digest(base);
        batch.payload = base;
        batch.key = .base(head.commit_seq, hash);
        batch.replaced = .{
            .base_seq = head.commit_seq,
            .base_ref = .{ .key = batch.key, .digest = hash, .byte_len = base.len },
            .superseded_deltas = prior.len,
            .superseded_base = head.base_ref,
        };
        head.base_ref = batch.replaced.?.base_ref;
    }
    return batch;
}

fn immutable(self: *Remote, key: []const u8, data: []const u8) !void {
    const etag = try self.store.putConditional(self.allocator, key, data, .if_absent);
    self.allocator.free(etag);
}

fn publish(self: *Remote, batch: *const Batch) ![]u8 {
    const staged = if (self.config.async_compaction and batch.replaced != null) batch.head.base_ref else null;
    if (batch.payload) |payload| {
        self.immutable(batch.key.slice(), payload) catch |err| {
            if (staged) |base| self.store.delete(base.key.slice()) catch {};
            return err;
        };
    }

    const etag = try self.replaceHead(&batch.head, staged);
    if (batch.replaced) |replaced| self.deleteSuperseded(replaced);
    return etag;
}

fn replaceHead(self: *Remote, next: *const Format.Head, staged: ?Format.Ref) ![]u8 {
    const bytes = next.encode(self.allocator) catch |err| {
        if (staged) |base| self.store.delete(base.key.slice()) catch {};
        return err;
    };
    defer self.allocator.free(bytes);

    return self.store.putConditional(self.allocator, "head", bytes, .{ .if_match = self.head_etag }) catch |err| switch (err) {
        error.PreconditionFailed, error.ObjectAlreadyExists => {
            errdefer if (staged) |base| self.store.delete(base.key.slice()) catch {};
            return self.reconcile(bytes);
        },
        error.OutcomeUnknown, error.RequestTimeout => self.reconcile(bytes),
        else => err,
    };
}

fn reconcile(self: *Remote, proposed: []const u8) ![]u8 {
    self.mutex.lockUncancelable(self.store.io);
    self.status = .recovery_required;
    self.stats.reconciliations += 1;
    self.mutex.unlock(self.store.io);

    const object = try self.required("head");
    defer self.allocator.free(object.data);
    errdefer self.allocator.free(object.etag);

    const actual = try Format.Head.decode(self.allocator, object.data);
    defer actual.deinit(self.allocator);
    if (actual.volume_id != self.head.volume_id or actual.block_count != self.head.block_count) return error.Corrupt;
    if (actual.write_epoch != self.head.write_epoch) return error.Fenced;
    if (actual.state == .occupied and actual.owner_id != self.head.owner_id) return error.Fenced;

    if (std.mem.eql(u8, object.data, proposed)) return object.etag;
    if (actual.state != .occupied) return error.Fenced;
    if (actual.commit_seq == self.head.commit_seq and actual.last_op_id == self.head.last_op_id)
        return error.OutcomeUnknown;
    return error.Corrupt;
}
