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
    compact_after_deltas: usize = 8,
    max_in_flight_uploads: usize = 2,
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
commit: ?Format.Commit = null,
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
    if (config.block_count == 0 or config.compact_after_deltas == 0 or config.max_in_flight_uploads == 0)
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

    const prior = try Format.Head.decode(current.data);
    if (prior.volume_id != config.volume_id or prior.block_count != config.block_count) return error.VolumeMismatch;
    if (prior.state == .occupied and !force) return error.HeadOccupied;
    if (prior.write_epoch == std.math.maxInt(u64)) return error.EpochExhausted;

    const self = try init(allocator, store, config);
    errdefer self.abandon();

    self.head = prior;
    self.head.state = .occupied;
    self.head.owner_id = config.owner_id;
    self.head.write_epoch += 1;

    const bytes = try self.head.encode(allocator);
    defer allocator.free(bytes);
    self.head_etag = try store.putConditional(allocator, "head", bytes, .{ .if_match = current.etag });

    self.stats.cold_start_gets = 1;
    try self.restore(&prior);
    self.accepted_seq = prior.commit_seq;
    self.durable_seq = prior.commit_seq;
    return self;
}

fn required(self: *Remote, key: []const u8) !RemoteStore.Object {
    return self.store.getWithEtag(self.allocator, key) catch |err| switch (err) {
        error.ObjectNotFound => error.Corrupt,
        else => err,
    };
}

fn loadCommit(self: *Remote, head: *const Format.Head) !Format.Commit {
    const object = try self.required(head.commit_key.slice());
    defer object.deinit(self.allocator);

    return Format.Commit.decode(self.allocator, object.data, head);
}

fn restore(self: *Remote, head: *const Format.Head) !void {
    if (head.commit_seq == 0) {
        if (!std.mem.eql(u8, &self.tree.logicalDigest(), &head.logical_digest)) return error.Corrupt;
        return;
    }

    self.commit = try self.loadCommit(head);
    const commit = &self.commit.?;
    try self.replay(commit, &self.tree, false);
    self.stats.cold_start_gets += 1 + @as(u64, @intFromBool(commit.base_ref != null)) + commit.deltas.len;
    self.updateCacheStats();
}

fn replay(self: *Remote, commit: *const Format.Commit, tree: *BlockTree, background: bool) !void {
    var epoch: u64 = 0;
    if (commit.base_ref) |base| {
        const object = try self.required(base.key.slice());
        defer object.deinit(self.allocator);
        epoch = try Format.applyBase(object.data, commit, tree);
    }

    for (commit.deltas) |*delta| {
        if (background) try self.checkCompaction();
        const object = try self.required(delta.object.key.slice());
        defer object.deinit(self.allocator);
        epoch = try Format.applyDelta(object.data, commit, delta, epoch, tree);
    }

    if (epoch != commit.write_epoch or !std.mem.eql(u8, &tree.logicalDigest(), &commit.logical_digest))
        return error.Corrupt;
}

fn startCompaction(self: *Remote) !void {
    if (!self.config.async_compaction or self.stopping or self.status != .active or
        self.compacting or self.ready_base != null) return;

    var snapshot = self.commit orelse return;
    if (snapshot.deltas.len < self.config.compact_after_deltas) return;

    self.joinWorker();
    snapshot.deltas = try self.allocator.dupe(Format.DeltaRef, snapshot.deltas);
    errdefer snapshot.deinit(self.allocator);

    self.worker = try self.store.io.concurrent(compact, .{ self, snapshot, self.head });
    self.compacting = true;
    self.compaction_error = null;
}

fn checkCompaction(self: *Remote) !void {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    if (self.stopping or self.status != .active) return error.Canceled;
}

fn buildBase(self: *Remote, snapshot: *const Format.Commit, head: *const Format.Head) !ReadyBase {
    try self.checkCompaction();
    var tree = try BlockTree.init(self.allocator, snapshot.block_count, self.config.treeConfig(self.store.io));
    defer tree.deinit();
    try self.replay(snapshot, &tree, true);

    try self.checkCompaction();
    const bytes = try Format.encodeBase(self.allocator, head, &tree);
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

fn compact(self: *Remote, snapshot: Format.Commit, head: Format.Head) void {
    const io = self.store.io;
    const result = self.buildBase(&snapshot, &head);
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
        if (self.clean_head == self.clean_queue.items.len) {
            self.clean_queue.clearRetainingCapacity();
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

fn enqueueDeletes(self: *Remote, prior: *const Format.Commit, replaced: ?ReadyBase) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    if (self.abandoning or self.cleaner_stopping) return;

    self.clean_queue.append(self.allocator, self.head.commit_key) catch {};
    if (replaced) |info| {
        if (info.superseded_base) |base| self.clean_queue.append(self.allocator, base.key) catch {};
        for (prior.deltas[0..info.superseded_deltas]) |delta|
            self.clean_queue.append(self.allocator, delta.object.key) catch {};
    }

    if (self.clean_head == self.clean_queue.items.len) return;

    if (self.cleaner == null) {
        self.cleaner = self.store.io.concurrent(cleanLoop, .{self}) catch null;
    }
    self.changed.broadcast(io);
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
    if (self.commit) |*commit| commit.deinit(self.allocator);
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

        const prior = self.commit orelse break;
        if (prior.deltas.len < self.config.compact_after_deltas *| 2) break;
        if (self.compaction_error) |err| {
            self.compaction_error = null;
            return err;
        }
        try self.startCompaction();
        self.changed.waitUncancelable(io, &self.mutex);
    }

    var batch = try self.prepare(swap_only);
    defer if (batch.payload) |payload| self.allocator.free(payload);
    errdefer batch.commit.deinit(self.allocator);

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
    if (self.commit) |*commit| commit.deinit(self.allocator);
    self.head = batch.head;
    self.head_etag = etag;
    self.commit = batch.commit;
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
    commit: Format.Commit,
    payload: ?[]u8 = null,
    key: Format.Key = .{},
    replaced: ?ReadyBase = null,
};

fn prepare(self: *Remote, swap_only: bool) !Batch {
    var head = self.head;
    head.commit_seq = self.accepted_seq;
    head.last_op_id = std.math.add(u64, head.last_op_id, 1) catch return error.SequenceExhausted;
    head.logical_digest = self.tree.logicalDigest();

    var batch = Batch{
        .head = head,
        .commit = .{
            .volume_id = head.volume_id,
            .write_epoch = head.write_epoch,
            .commit_seq = head.commit_seq,
            .op_id = head.last_op_id,
            .block_count = head.block_count,
            .logical_digest = head.logical_digest,
        },
        .replaced = self.ready_base,
    };

    var prior: []const Format.DeltaRef = &.{};
    if (self.commit) |old| {
        batch.commit.base_ref = old.base_ref;
        prior = old.deltas;
    }

    if (!self.config.async_compaction and prior.len + 1 >= self.config.compact_after_deltas) {
        const bytes = try Format.encodeBase(self.allocator, &head, &self.tree);
        const hash = Format.digest(bytes);
        batch.payload = bytes;
        batch.key = .base(head.commit_seq, hash);
        const ref = Format.Ref{ .key = batch.key, .digest = hash, .byte_len = bytes.len };
        batch.replaced = .{
            .base_seq = head.commit_seq,
            .base_ref = ref,
            .superseded_deltas = prior.len,
            .superseded_base = batch.commit.base_ref,
        };
        batch.commit.base_ref = ref;
        return batch;
    }

    if (batch.replaced) |base| {
        std.debug.assert(prior[base.superseded_deltas - 1].seq_end == base.base_seq);
        batch.commit.base_ref = base.base_ref;
        prior = prior[base.superseded_deltas..];
    }

    if (swap_only) {
        batch.commit.deltas = try self.allocator.dupe(Format.DeltaRef, prior);
        return batch;
    }

    const bytes = try Format.encodeDelta(self.allocator, &head, self.pending.items);
    errdefer self.allocator.free(bytes);

    const start = self.durable_seq + 1;
    const hash = Format.digest(bytes);
    batch.payload = bytes;
    batch.key = .delta(start, head.commit_seq, hash);

    const deltas = try self.allocator.alloc(Format.DeltaRef, prior.len + 1);
    @memcpy(deltas[0..prior.len], prior);
    deltas[prior.len] = .{
        .object = .{ .key = batch.key, .digest = hash, .byte_len = bytes.len },
        .seq_start = start,
        .seq_end = head.commit_seq,
    };
    batch.commit.deltas = deltas;
    return batch;
}

fn immutable(self: *Remote, key: []const u8, data: []const u8) !void {
    const etag = try self.store.putConditional(self.allocator, key, data, .if_absent);
    self.allocator.free(etag);
}

fn uploadBatch(self: *Remote, batch: *Batch) !void {
    const record = try batch.commit.encode(self.allocator);
    defer self.allocator.free(record);

    batch.head.commit_digest = Format.digest(record);
    batch.head.commit_key = .commit(batch.head.commit_seq, batch.head.commit_digest);
    const key = batch.head.commit_key.slice();

    if (batch.payload == null or self.config.max_in_flight_uploads == 1) {
        if (batch.payload) |payload| try self.immutable(batch.key.slice(), payload);
        try self.immutable(key, record);
    } else {
        const io = self.store.io;
        var upload = io.async(immutable, .{ self, batch.key.slice(), batch.payload.? });
        const result = self.immutable(key, record);
        try upload.await(io);
        try result;
    }
}

fn publish(self: *Remote, batch: *Batch) ![]u8 {
    const staged = if (self.config.async_compaction and batch.replaced != null) batch.commit.base_ref else null;
    self.uploadBatch(batch) catch |err| {
        if (staged) |base| self.store.delete(base.key.slice()) catch {};
        return err;
    };

    const etag = try self.replaceHead(&batch.head, staged);
    if (self.commit) |*prior| {
        if (self.config.async_compaction) {
            self.enqueueDeletes(prior, batch.replaced);
        } else {
            self.store.delete(self.head.commit_key.slice()) catch {};
            if (batch.replaced) |replaced| {
                if (replaced.superseded_base) |base| self.store.delete(base.key.slice()) catch {};
                for (prior.deltas[0..replaced.superseded_deltas]) |delta|
                    self.store.delete(delta.object.key.slice()) catch {};
            }
        }
    }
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

    const actual = try Format.Head.decode(object.data);
    if (actual.volume_id != self.head.volume_id or actual.block_count != self.head.block_count) return error.Corrupt;
    const landed = std.mem.eql(u8, object.data, proposed);
    if (!landed and (actual.write_epoch != self.head.write_epoch or actual.owner_id != self.head.owner_id or
        actual.state != .occupied)) return error.Fenced;

    if (actual.commit_seq != 0) {
        const commit = try self.loadCommit(&actual);
        commit.deinit(self.allocator);
    }
    if (landed) return object.etag;

    const previous = try self.head.encode(self.allocator);
    defer self.allocator.free(previous);
    if (!std.mem.eql(u8, object.data, previous)) return error.Corrupt;

    return error.OutcomeUnknown;
}
