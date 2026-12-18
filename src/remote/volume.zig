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
    spill_dir: ?[]const u8 = null,
    async_compaction: bool = true,

    fn treeConfig(self: Config, io: std.Io) BlockTree.Config {
        return .{
            .io = io,
            .cache_blocks = if (self.cache_bytes) |bytes| bytes / @sizeOf(Block) else null,
            .spill_dir = self.spill_dir,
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

const AcquireMode = enum { normal, takeover };
const ReplayMode = enum { foreground, background };
const StopMode = enum { drain, abandon };

const FlushOptions = struct {
    swap_only: bool = false,
    allow_compaction: bool = true,
};

const ReadyBase = struct {
    base_seq: u64,
    base_ref: Format.Ref,
    superseded_deltas: usize,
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
    if (config.block_count == 0) return error.InvalidConfig;
    if (config.compact_after_deltas == 0) return error.InvalidConfig;
    if (config.max_unacked_bytes < @sizeOf(Block)) return error.InvalidConfig;

    const self = try allocator.create(Remote);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .store = store,
        .config = config,
        .tree = try .init(allocator, config.block_count, config.treeConfig(store.io)),
        .head = .{
            .volume_id = 0,
            .block_count = 0,
            .write_epoch = 0,
            .state = .vacant,
            .owner_id = 0,
            .logical_digest = @splat(0),
        },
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
    std.debug.assert(self.head.write_epoch == 1);
    std.debug.assert(self.durable_seq == self.accepted_seq);
    return self;
}

pub fn open(allocator: Allocator, store: RemoteStore, config: Config) !*Remote {
    return acquire(allocator, store, config, .normal);
}

pub fn takeover(allocator: Allocator, store: RemoteStore, config: Config) !*Remote {
    return acquire(allocator, store, config, .takeover);
}

fn acquire(
    allocator: Allocator,
    store: RemoteStore,
    config: Config,
    mode: AcquireMode,
) !*Remote {
    const current = try store.getWithEtag(allocator, "head");
    defer current.deinit(allocator);

    var prior = try Format.Head.decode(allocator, current.data);
    defer prior.deinit(allocator);

    if (prior.volume_id != config.volume_id) return error.VolumeMismatch;
    if (prior.block_count != config.block_count) return error.VolumeMismatch;
    if (prior.state == .occupied and mode == .normal) return error.HeadOccupied;
    if (prior.write_epoch == std.math.maxInt(u64)) return error.EpochExhausted;

    const self = try init(allocator, store, config);
    errdefer self.abandon();

    self.stats.cold_start_gets = 1;
    if (mode == .normal) {
        try self.replay(&prior, &self.tree, .foreground);
    }

    self.head = prior;
    prior.deltas = &.{};
    self.head.state = .occupied;
    self.head.owner_id = config.owner_id;
    self.head.write_epoch += 1;

    const bytes = try self.head.encode(allocator);
    defer allocator.free(bytes);

    self.head_etag = try store.putConditional(
        allocator,
        "head",
        bytes,
        .{ .if_match = current.etag },
    );

    if (mode == .takeover) {
        try self.replay(&self.head, &self.tree, .foreground);
    }

    self.updateCacheStats();
    self.accepted_seq = self.head.commit_seq;
    self.durable_seq = self.head.commit_seq;
    std.debug.assert(self.head.state == .occupied);
    std.debug.assert(self.head.write_epoch >= self.head.commit_epoch);
    std.debug.assert(self.durable_seq == self.accepted_seq);
    return self;
}

fn required(self: *Remote, key: []const u8) anyerror!RemoteStore.Object {
    return self.store.getWithEtag(self.allocator, key) catch |err| switch (err) {
        error.ObjectNotFound => error.Corrupt,
        else => err,
    };
}

fn replay(
    self: *Remote,
    head: *const Format.Head,
    tree: *BlockTree,
    mode: ReplayMode,
) !void {
    const background = mode == .background;
    var epoch: u64 = 0;

    if (head.base_ref) |base| {
        if (!background) self.stats.cold_start_gets += 1;

        const object = try self.required(base.key.slice());
        defer object.deinit(self.allocator);

        epoch = try Format.applyBase(object.data, head, tree);
    }

    const wave_limit = 8;
    var index: usize = 0;
    while (index < head.deltas.len) {
        if (background) try self.checkCompaction();
        if (head.deltas[index].payload == .inline_data) {
            const delta = &head.deltas[index];
            epoch = try Format.applyDelta(delta.payload.inline_data, head, delta, epoch, tree);
            index += 1;
            continue;
        }

        var external_indices: [wave_limit]usize = undefined;
        var wave_len: usize = 0;
        var scan = index;
        while (scan < head.deltas.len and wave_len < wave_limit) : (scan += 1) {
            if (head.deltas[scan].payload == .external) {
                external_indices[wave_len] = scan;
                wave_len += 1;
            }
        }
        std.debug.assert(wave_len >= 1);

        if (wave_len == 1) {
            const delta = &head.deltas[index];
            if (!background) self.stats.cold_start_gets += 1;

            const object = try self.required(delta.payload.external.key.slice());
            defer object.deinit(self.allocator);

            epoch = try Format.applyDelta(object.data, head, delta, epoch, tree);
            index += 1;
            continue;
        }

        const io = self.store.io;
        var futures: [wave_limit]std.Io.Future(anyerror!RemoteStore.Object) = undefined;
        var launched: usize = 0;
        var consumed: usize = 0;
        defer {
            for (futures[consumed..launched]) |*fut| {
                if (fut.cancel(io)) |obj| obj.deinit(self.allocator) else |_| {}
            }
        }

        for (external_indices[0..wave_len]) |delta_idx| {
            const key = head.deltas[delta_idx].payload.external.key.slice();
            futures[launched] = io.concurrent(required, .{ self, key }) catch break;
            launched += 1;
        }

        const wave_end = external_indices[wave_len - 1] + 1;
        var ext_pos: usize = 0;

        while (index < wave_end) : (index += 1) {
            if (background) try self.checkCompaction();

            const delta = &head.deltas[index];
            switch (delta.payload) {
                .inline_data => |bytes| {
                    epoch = try Format.applyDelta(bytes, head, delta, epoch, tree);
                },
                .external => |ref| {
                    if (!background) self.stats.cold_start_gets += 1;

                    const object = if (ext_pos < launched) blk: {
                        const res = futures[ext_pos].await(io);
                        consumed = ext_pos + 1;
                        break :blk try res;
                    } else try self.required(ref.key.slice());
                    defer object.deinit(self.allocator);

                    ext_pos += 1;
                    epoch = try Format.applyDelta(object.data, head, delta, epoch, tree);
                },
            }
        }
        std.debug.assert(ext_pos == wave_len);
    }

    if (epoch != head.commit_epoch) return error.Corrupt;
    if (!std.mem.eql(u8, &tree.logicalDigest(), &head.logical_digest)) return error.Corrupt;
}

fn compactionDue(deltas: []const Format.Delta, threshold: usize, inline_cap: usize) bool {
    var external: usize = 0;
    var inline_count: usize = 0;
    var inline_bytes: usize = 0;

    for (deltas) |delta| {
        switch (delta.payload) {
            .external => external += 1,
            .inline_data => |bytes| {
                inline_count += 1;
                inline_bytes += bytes.len;
            },
        }
    }

    if (inline_cap > 0 and inline_count >= 2 and inline_bytes >= inline_cap * 3 / 4) {
        return true;
    }
    if (deltas.len < threshold) return false;
    return deltas.len >= threshold *| 4 or external >= threshold;
}

fn startCompaction(self: *Remote) !void {
    if (!self.config.async_compaction or self.stopping or self.status != .active) return;
    if (self.compacting or self.ready_base != null) return;

    const due = compactionDue(
        self.head.deltas,
        self.config.compact_after_deltas,
        self.config.max_inline_head_bytes,
    );
    if (!due) return;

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

    if (self.stopping or self.status != .active) return error.CompactionAborted;
}

fn baseRef(seq: u64, bytes: []const u8) Format.Ref {
    const hash = Format.digest(bytes);
    return .{ .key = .base(seq, hash), .digest = hash, .byte_len = bytes.len };
}

fn buildBase(self: *Remote, snapshot: *const Format.Head) !ReadyBase {
    try self.checkCompaction();

    var tree = try BlockTree.init(
        self.allocator,
        snapshot.block_count,
        self.config.treeConfig(self.store.io),
    );
    defer tree.deinit();

    try self.replay(snapshot, &tree, .background);
    try self.checkCompaction();

    const bytes = try Format.encodeBase(self.allocator, snapshot, &tree);
    defer self.allocator.free(bytes);

    const ref = baseRef(snapshot.commit_seq, bytes);
    try self.checkCompaction();

    self.immutable(ref.key.slice(), bytes) catch |err| switch (err) {
        error.ObjectAlreadyExists, error.OutcomeUnknown, error.RequestTimeout => {
            try self.checkCompaction();

            const existing = try self.required(ref.key.slice());
            defer existing.deinit(self.allocator);

            try ref.verifyBytes(existing.data);
        },
        else => return err,
    };

    return .{
        .base_seq = snapshot.commit_seq,
        .base_ref = ref,
        .superseded_deltas = snapshot.deltas.len,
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
        if (err != error.CompactionAborted) self.compaction_error = err;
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

fn stopWorker(self: *Remote, mode: StopMode) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    self.stopping = true;
    if (mode == .abandon) self.abandoning = true;
    self.changed.broadcast(io);
    self.mutex.unlock(io);

    self.joinWorker();
}

fn stopCleaner(self: *Remote, mode: StopMode) void {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    self.cleaner_stopping = true;
    if (mode == .abandon) self.abandoning = true;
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
        std.debug.assert(self.clean_head <= self.clean_queue.items.len);
        while (self.clean_head == self.clean_queue.items.len) {
            if (self.cleaner_stopping or self.abandoning) return;
            self.changed.waitUncancelable(io, &self.mutex);
        }
        if (self.abandoning) return;

        const key = self.clean_queue.items[self.clean_head];
        self.clean_head += 1;
        const remaining = self.clean_queue.items[self.clean_head..];
        if (self.clean_head >= remaining.len) {
            std.mem.copyForwards(
                Format.Key,
                self.clean_queue.items[0..remaining.len],
                remaining,
            );
            self.clean_queue.shrinkRetainingCapacity(remaining.len);
            self.clean_head = 0;
        }
        std.debug.assert(self.clean_head <= self.clean_queue.items.len);

        self.deleting = true;
        self.mutex.unlock(io);

        self.store.delete(key.slice()) catch {};

        self.mutex.lockUncancelable(io);
        self.deleting = false;
        if (self.clean_head == self.clean_queue.items.len) self.changed.broadcast(io);
    }
}

fn deleteSuperseded(self: *Remote, deltas: []const Format.Delta) void {
    const io = self.store.io;
    if (self.config.async_compaction) self.mutex.lockUncancelable(io);
    defer if (self.config.async_compaction) self.mutex.unlock(io);

    if (self.abandoning or self.cleaner_stopping) return;

    if (self.head.base_ref) |base| self.deleteObject(base.key);
    for (deltas) |delta| {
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
    self.stopWorker(.abandon);
    self.stopCleaner(.abandon);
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
    defer self.stopCleaner(.abandon);
    defer if (self.ready_base) |base| self.store.delete(base.base_ref.key.slice()) catch {};

    {
        defer self.stopWorker(.drain);
        if (self.status != .active) return;
        if (self.accepted_seq != self.durable_seq) {
            _ = try self.flushBatch(.{ .swap_only = false, .allow_compaction = false });
        }
    }

    if (self.ready_base != null) {
        _ = try self.flushBatch(.{ .swap_only = true, .allow_compaction = false });
    }
    self.stopCleaner(.drain);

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

    std.debug.assert(self.durable_seq <= self.accepted_seq);
    try self.checkAdmission();
    if (block_id >= self.tree.block_count) return error.OutOfBounds;
    if (self.accepted_seq == std.math.maxInt(u64)) return error.SequenceExhausted;

    const max_unacked_blocks = self.config.max_unacked_bytes / @sizeOf(Block);
    if (self.accepted_seq - self.durable_seq >= max_unacked_blocks) {
        return error.UnackedLimitExceeded;
    }

    try self.pending.ensureUnusedCapacity(self.allocator, 1);
    if (data) |block| {
        try self.tree.set(block_id, block);
    } else {
        self.tree.clear(block_id);
    }

    self.updateCacheStats();
    self.pending.appendAssumeCapacity(.{
        .block_id = block_id,
        .data = if (data) |block| block.* else null,
    });
    self.accepted_seq += 1;
    std.debug.assert(self.durable_seq < self.accepted_seq);
    return self.accepted_seq;
}

pub fn flush(self: *Remote) !u64 {
    return self.flushBatch(.{ .swap_only = false, .allow_compaction = true });
}

fn flushBatch(self: *Remote, options: FlushOptions) !u64 {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    std.debug.assert(self.durable_seq <= self.accepted_seq);
    self.stats.flushes += 1;
    const target = self.accepted_seq;
    var canceled_retries: usize = 0;

    while (true) {
        while (self.uploading and target > self.durable_seq) {
            self.changed.waitUncancelable(io, &self.mutex);
        }

        try self.checkAdmission();
        if (options.swap_only) break;
        if (target <= self.durable_seq) return self.durable_seq;
        if (!self.config.async_compaction or self.ready_base != null) break;

        if (!compactionDue(self.head.deltas, self.config.compact_after_deltas *| 2, 0)) break;
        if (self.compaction_error) |err| {
            self.compaction_error = null;
            if (err == error.Canceled and canceled_retries == 0) {
                canceled_retries += 1;
            } else {
                return err;
            }
        }
        try self.startCompaction();
        self.changed.waitUncancelable(io, &self.mutex);
    }

    const batch = try self.prepare(options.swap_only);
    self.ready_base = null;
    self.pending.clearRetainingCapacity();
    self.uploading = true;
    defer {
        self.uploading = false;
        self.changed.broadcast(io);
    }

    self.mutex.unlock(io);
    const result = batch.publish(self);
    self.mutex.lockUncancelable(io);

    try batch.finish(self, result);
    if (options.allow_compaction) {
        self.startCompaction() catch |err| {
            self.compaction_error = err;
        };
    }

    std.debug.assert(self.durable_seq <= self.accepted_seq);
    std.debug.assert(self.head.commit_seq == self.durable_seq);
    return self.durable_seq;
}

const Batch = struct {
    head: Format.Head,
    superseded: ?[]const Format.Delta = null,
    bytes: []const u8 = &.{},
    upload_key: ?Format.Key = null,

    fn publish(self: *const Batch, volume: *Remote) ![]u8 {
        const staged = if (volume.config.async_compaction and self.superseded != null)
            self.head.base_ref
        else
            null;

        if (self.upload_key) |key| {
            volume.immutable(key.slice(), self.bytes) catch |err| {
                if (staged) |base| volume.store.delete(base.key.slice()) catch {};
                return err;
            };
        }

        const etag = try volume.replaceHead(&self.head, staged);
        if (self.superseded) |deltas| volume.deleteSuperseded(deltas);
        return etag;
    }

    fn finish(self: *const Batch, volume: *Remote, result: anyerror![]u8) !void {
        const allocator = volume.allocator;
        const etag = result catch |err| {
            allocator.free(self.bytes);
            allocator.free(self.head.deltas);
            volume.status = if (err == error.Fenced) .fenced else .recovery_required;
            return err;
        };

        std.debug.assert(self.head.commit_seq >= volume.durable_seq);
        if (self.upload_key != null) allocator.free(self.bytes);
        if (self.superseded) |deltas| {
            for (deltas) |delta| delta.deinit(allocator);
            volume.stats.compactions += 1;
        }
        allocator.free(volume.head.deltas);
        allocator.free(volume.head_etag);

        volume.head = self.head;
        volume.head_etag = etag;
        volume.durable_seq = self.head.commit_seq;
        volume.status = .active;
        volume.stats.batches += 1;
    }
};

fn prepare(self: *Remote, swap_only: bool) !Batch {
    std.debug.assert(self.durable_seq <= self.accepted_seq);
    var batch = Batch{ .head = self.head };
    const head = &batch.head;
    head.commit_seq = self.accepted_seq;
    head.last_op_id = std.math.add(u64, head.last_op_id, 1) catch {
        return error.SequenceExhausted;
    };
    head.commit_epoch = head.write_epoch;
    head.logical_digest = self.tree.logicalDigest();

    if (self.ready_base) |base| {
        std.debug.assert(base.superseded_deltas > 0);
        std.debug.assert(base.superseded_deltas <= head.deltas.len);
        std.debug.assert(head.deltas[base.superseded_deltas - 1].seq_end == base.base_seq);
        batch.superseded = head.deltas[0..base.superseded_deltas];
        head.base_ref = base.base_ref;
        head.deltas = head.deltas[base.superseded_deltas..];
    }

    const prior = head.deltas;
    const next_count = prior.len + @as(usize, @intFromBool(!swap_only));
    const deltas = try self.allocator.alloc(Format.Delta, next_count);
    errdefer self.allocator.free(deltas);

    @memcpy(deltas[0..prior.len], prior);
    head.deltas = deltas;
    if (swap_only) return batch;

    var remaining = self.config.max_inline_head_bytes;
    var external_count: usize = 0;
    var inline_count: usize = 0;
    for (prior) |delta| {
        switch (delta.payload) {
            .inline_data => |bytes| {
                remaining -|= bytes.len;
                inline_count += 1;
            },
            .external => external_count += 1,
        }
    }

    const projected_len = Format.encodedDeltaSize(self.pending.items);
    const next_external = projected_len > remaining;

    if (!self.config.async_compaction) {
        const threshold = self.config.compact_after_deltas;
        const total_deltas = prior.len + 1;
        const total_external = external_count + @as(usize, @intFromBool(next_external));
        const total_inline = inline_count + @as(usize, @intFromBool(!next_external));
        const inline_cap = self.config.max_inline_head_bytes;
        const inline_used = inline_cap - remaining + if (next_external) 0 else projected_len;
        const inline_full = inline_cap > 0 and total_inline >= 2 and
            inline_used >= inline_cap * 3 / 4;

        if (inline_full or (total_deltas >= threshold and
            (total_deltas >= threshold *| 4 or total_external >= threshold)))
        {
            batch.bytes = try Format.encodeBase(self.allocator, head, &self.tree);
            self.allocator.free(deltas);
            head.deltas = &.{};

            const ref = baseRef(head.commit_seq, batch.bytes);
            head.base_ref = ref;
            batch.upload_key = ref.key;
            batch.superseded = prior;
            return batch;
        }
    }

    const bytes = try Format.encodeDelta(self.allocator, head, self.pending.items);
    batch.bytes = bytes;
    const start = self.durable_seq + 1;

    deltas[prior.len] = .{
        .seq_start = start,
        .seq_end = head.commit_seq,
        .payload = .{ .inline_data = bytes },
    };

    if (next_external) {
        const hash = Format.digest(bytes);
        const key = Format.Key.delta(start, head.commit_seq, hash);
        batch.upload_key = key;
        deltas[prior.len].payload = .{
            .external = .{ .key = key, .digest = hash, .byte_len = bytes.len },
        };
    }

    return batch;
}

fn immutable(self: *Remote, key: []const u8, data: []const u8) !void {
    const etag = try self.store.putConditional(self.allocator, key, data, .if_absent);
    self.allocator.free(etag);
}

fn replaceHead(self: *Remote, next: *const Format.Head, staged: ?Format.Ref) ![]u8 {
    const bytes = next.encode(self.allocator) catch |err| {
        if (staged) |base| self.store.delete(base.key.slice()) catch {};
        return err;
    };
    defer self.allocator.free(bytes);

    return self.store.putConditional(
        self.allocator,
        "head",
        bytes,
        .{ .if_match = self.head_etag },
    ) catch |err| switch (err) {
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
    self.stats.reconciliations += 1;
    self.mutex.unlock(self.store.io);

    const object = try self.required("head");
    defer self.allocator.free(object.data);
    errdefer self.allocator.free(object.etag);

    const actual = try Format.Head.decode(self.allocator, object.data);
    defer actual.deinit(self.allocator);

    if (actual.volume_id != self.head.volume_id) return error.Corrupt;
    if (actual.block_count != self.head.block_count) return error.Corrupt;
    if (actual.write_epoch != self.head.write_epoch) return error.Fenced;
    if (actual.state == .occupied and actual.owner_id != self.head.owner_id) return error.Fenced;

    if (std.mem.eql(u8, object.data, proposed)) return object.etag;
    if (actual.state != .occupied) return error.Fenced;
    if (actual.commit_seq == self.head.commit_seq and actual.last_op_id == self.head.last_op_id) {
        return error.OutcomeUnknown;
    }
    return error.Corrupt;
}
