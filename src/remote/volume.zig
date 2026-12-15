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
};

pub const Stats = struct {
    flushes: u64 = 0,
    batches: u64 = 0,
    compactions: u64 = 0,
    cold_start_gets: u64 = 0,
    reconciliations: u64 = 0,
};

pub const Status = enum { active, recovery_required, fenced };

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
        .tree = try .init(allocator, config.block_count),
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
    if (head.commit_seq != 0) {
        self.commit = try self.loadCommit(head);
        self.stats.cold_start_gets += 1;
        const commit = &self.commit.?;
        var epoch: u64 = 0;

        if (commit.base_ref) |base| {
            const object = try self.required(base.key.slice());
            defer object.deinit(self.allocator);

            epoch = try Format.applyBase(object.data, commit, &self.tree);
            self.stats.cold_start_gets += 1;
        }

        for (commit.deltas) |*delta| {
            const object = try self.required(delta.object.key.slice());
            defer object.deinit(self.allocator);

            epoch = try Format.applyDelta(object.data, commit, delta, epoch, &self.tree);
            self.stats.cold_start_gets += 1;
        }
        if (epoch != commit.write_epoch) return error.Corrupt;
    }
    if (!std.mem.eql(u8, &self.tree.logicalDigest(), &head.logical_digest)) return error.Corrupt;
}

pub fn abandon(self: *Remote) void {
    self.allocator.free(self.head_etag);
    self.tree.deinit();
    self.pending.deinit(self.allocator);
    if (self.commit) |*commit| commit.deinit(self.allocator);
    self.allocator.destroy(self);
}

pub fn close(self: *Remote) !void {
    defer self.abandon();
    if (self.status != .active) return;

    if (self.accepted_seq != self.durable_seq) _ = try self.flush();
    var vacant = self.head;
    vacant.state = .vacant;
    vacant.owner_id = 0;

    const etag = try self.replaceHead(&vacant);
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

pub fn read(self: *Remote, block_id: u64, out: *Block) !void {
    self.mutex.lockUncancelable(self.store.io);
    defer self.mutex.unlock(self.store.io);

    if (block_id >= self.tree.block_count) return error.OutOfBounds;
    self.tree.read(block_id, out);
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

    self.pending.appendAssumeCapacity(.{ .block_id = block_id, .data = if (data) |block| block.* else null });
    self.accepted_seq += 1;
    return self.accepted_seq;
}

pub fn flush(self: *Remote) !u64 {
    const io = self.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    self.stats.flushes += 1;
    const target = self.accepted_seq;
    while (self.uploading and target > self.durable_seq)
        self.changed.waitUncancelable(io, &self.mutex);

    try self.checkAdmission();
    if (target <= self.durable_seq) return self.durable_seq;

    var batch = try self.prepare();
    defer self.allocator.free(batch.payload);
    errdefer batch.commit.deinit(self.allocator);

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
    if (batch.compact) self.stats.compactions += 1;
    return self.durable_seq;
}

const Batch = struct {
    head: Format.Head,
    commit: Format.Commit,
    payload: []u8,
    key: Format.Key,
    compact: bool,
};

fn prepare(self: *Remote) !Batch {
    var head = self.head;
    head.commit_seq = self.accepted_seq;
    head.last_op_id = std.math.add(u64, head.last_op_id, 1) catch return error.SequenceExhausted;
    head.logical_digest = self.tree.logicalDigest();

    const prior: []const Format.DeltaRef = if (self.commit) |commit| commit.deltas else &.{};
    const compact = prior.len + 1 >= self.config.compact_after_deltas;
    const payload = if (compact)
        try Format.encodeBase(self.allocator, &head, &self.tree)
    else
        try Format.encodeDelta(self.allocator, &head, self.pending.items);
    errdefer self.allocator.free(payload);

    const hash = Format.digest(payload);
    const start = self.durable_seq + 1;
    const key = if (compact)
        Format.Key.base(head.commit_seq, hash)
    else
        Format.Key.delta(start, head.commit_seq, hash);

    const ref = Format.Ref{ .key = key, .digest = hash, .byte_len = payload.len };
    var commit = Format.Commit{
        .volume_id = head.volume_id,
        .write_epoch = head.write_epoch,
        .commit_seq = head.commit_seq,
        .op_id = head.last_op_id,
        .block_count = head.block_count,
        .logical_digest = head.logical_digest,
    };

    if (compact) {
        commit.base_ref = ref;
    } else {
        const deltas = try self.allocator.alloc(Format.DeltaRef, prior.len + 1);
        @memcpy(deltas[0..prior.len], prior);
        deltas[prior.len] = .{ .object = ref, .seq_start = start, .seq_end = head.commit_seq };
        commit.deltas = deltas;
        if (self.commit) |old| commit.base_ref = old.base_ref;
    }
    return .{ .head = head, .commit = commit, .payload = payload, .key = key, .compact = compact };
}

fn immutable(self: *Remote, key: []const u8, data: []const u8) !void {
    const etag = try self.store.putConditional(self.allocator, key, data, .if_absent);
    self.allocator.free(etag);
}

fn publish(self: *Remote, batch: *Batch) ![]u8 {
    const record = try batch.commit.encode(self.allocator);
    defer self.allocator.free(record);

    batch.head.commit_digest = Format.digest(record);
    batch.head.commit_key = .commit(batch.head.commit_seq, batch.head.commit_digest);
    const key = batch.head.commit_key.slice();

    if (self.config.max_in_flight_uploads == 1) {
        try self.immutable(batch.key.slice(), batch.payload);
        try self.immutable(key, record);
    } else {
        const io = self.store.io;
        var upload = io.async(immutable, .{ self, batch.key.slice(), batch.payload });
        const result = self.immutable(key, record);
        try upload.await(io);
        try result;
    }

    const etag = try self.replaceHead(&batch.head);
    if (self.commit) |prior| {
        self.store.delete(self.head.commit_key.slice()) catch {};
        if (batch.compact) {
            if (prior.base_ref) |base| self.store.delete(base.key.slice()) catch {};
            for (prior.deltas) |delta| self.store.delete(delta.object.key.slice()) catch {};
        }
    }
    return etag;
}

fn replaceHead(self: *Remote, next: *const Format.Head) ![]u8 {
    const bytes = try next.encode(self.allocator);
    defer self.allocator.free(bytes);

    return self.store.putConditional(self.allocator, "head", bytes, .{ .if_match = self.head_etag }) catch |err| switch (err) {
        error.PreconditionFailed, error.ObjectAlreadyExists, error.OutcomeUnknown, error.RequestTimeout => self.reconcile(bytes),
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
