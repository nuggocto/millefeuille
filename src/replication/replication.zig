const std = @import("std");
const types = @import("../engine/types.zig");
const Volume = @import("../engine/volume.zig");
const Authority = @import("authority.zig");
const State = @import("replica_state.zig");
pub const Wire = @import("repl_protocol.zig");
const Epoch = types.WriteEpoch;
const VolumeId = types.VolumeId;
const Block = types.Block;
const BlockId = types.BlockId;

pub const Message = Wire.Message;
pub const DurabilityMode = enum { local, local_plus_one };

pub const Link = struct {
    context: *anyopaque,
    exchange: *const fn (*anyopaque, *const Message) anyerror!Message,

    pub fn request(self: Link, message: *const Message) !Message {
        return self.exchange(self.context, message);
    }
};

pub const Follower = struct {
    const ResyncState = enum { complete, in_progress };

    volume: *Volume,
    received_seq: u64,
    durable_seq: u64,
    needs_resync: bool,
    failed: bool = false,
    serving: bool = false,
    session: ?Wire.Begin = null,
    next_block: u64 = 0,

    pub fn open(volume: *Volume) !Follower {
        if (volume.state != .healthy) return error.RecoveryRequired;
        if (volume.frontiers().accepted.value != volume.frontiers().durable.value) {
            return error.UnflushedWrites;
        }

        const state = try State.load(volume);
        return .{
            .volume = volume,
            .received_seq = state.durable_seq,
            .durable_seq = state.durable_seq,
            .needs_resync = state.resync_in_progress,
        };
    }

    fn id(self: *const Follower) VolumeId {
        return self.volume.lab.geometry.volume_id;
    }

    fn reject(self: *const Follower, reason: Wire.Reason) Message {
        return .{ .reject = .{
            .volume_id = self.id(),
            .current_epoch = self.volume.writeEpoch(),
            .reason = reason,
        } };
    }

    fn ack(self: *const Follower) Message {
        std.debug.assert(self.durable_seq <= self.received_seq);
        return .{ .ack = .{
            .volume_id = self.id(),
            .epoch = self.volume.writeEpoch(),
            .received_seq = self.received_seq,
            .durable_seq = self.durable_seq,
        } };
    }

    fn gap(self: *const Follower) Message {
        std.debug.assert(self.durable_seq <= self.received_seq);
        return .{ .gap = .{
            .volume_id = self.id(),
            .epoch = self.volume.writeEpoch(),
            .expected_seq = self.received_seq +| 1,
            .received_seq = self.received_seq,
            .durable_seq = self.durable_seq,
            .needs_resync = self.needs_resync,
        } };
    }

    fn publish(self: *Follower, seq: u64, resync: ResyncState) !void {
        const incomplete = resync == .in_progress;
        const state: State = .{
            .epoch = self.volume.writeEpoch(),
            .durable_seq = seq,
            .resync_in_progress = incomplete,
        };
        try state.store(self.volume);
        self.durable_seq = seq;
        self.received_seq = seq;
        self.needs_resync = incomplete;
    }

    fn apply(self: *Follower, epoch: Epoch, block: BlockId, data: *const ?Block) !void {
        if (data.*) |*bytes| {
            _ = try self.volume.writeWithEpoch(epoch, block, bytes);
        } else {
            _ = try self.volume.discardWithEpoch(epoch, block);
        }
    }

    pub fn handle(self: *Follower, request: *const Message) Message {
        if (!std.mem.eql(u8, &request.volumeId(), &self.id())) return self.reject(.wrong_volume);
        if (!request.isRequest()) return self.reject(.invalid_sequence);

        const epoch = request.writeEpoch();
        if (epoch.value == 0 or epoch.value < self.volume.writeEpoch().value) {
            return self.reject(.stale_epoch);
        }
        if (self.failed or self.volume.state != .healthy) {
            return self.reject(.recovery_required);
        }

        return self.process(request, epoch) catch {
            self.failed = true;
            return self.reject(.recovery_required);
        };
    }

    fn process(self: *Follower, request: *const Message, epoch: Epoch) !Message {
        const count = self.volume.lab.geometry.block_count;
        const advancing = epoch.value > self.volume.writeEpoch().value;
        if (advancing) {
            try self.volume.adoptEpoch(epoch);
            self.session = null;

            if (request.* != .resync_begin or request.resync_begin.block_count != count) {
                const populated = self.volume.frontiers().durable.value != 0 or
                    self.received_seq != 0;
                const resync: ResyncState = if (self.needs_resync or populated)
                    .in_progress
                else
                    .complete;
                try self.publish(0, resync);
            }
        }

        switch (request.*) {
            .append => |*entry| {
                if (self.needs_resync) return self.gap();
                if (entry.seq == 0 or entry.block_id.value >= count) {
                    return self.reject(.invalid_sequence);
                }
                if ((entry.kind == .write) != (entry.data != null)) {
                    return self.reject(.invalid_sequence);
                }
                if (entry.seq <= self.received_seq) return self.ack();
                if (entry.seq != self.received_seq + 1) return self.gap();

                try self.apply(epoch, entry.block_id, &entry.data);
                self.received_seq = entry.seq;
            },

            .flush => |flush| {
                if (self.needs_resync or self.received_seq < flush.target_seq) return self.gap();
                if (self.durable_seq < self.received_seq) {
                    _ = try self.volume.flushWithEpoch(epoch);
                    try self.publish(self.received_seq, .complete);
                }
            },

            .resync_begin => |begin| {
                if (begin.block_count != count) return self.reject(.resync_mismatch);
                if (!advancing and begin.baseline_seq < self.received_seq) {
                    return self.reject(.resync_mismatch);
                }
                try self.publish(0, .in_progress);
                self.session = begin;
                self.next_block = 0;
            },

            .resync_block => |*part| {
                const session = self.session orelse return self.gap();
                if (session.baseline_seq != part.baseline_seq) {
                    return self.reject(.resync_mismatch);
                }
                if (part.block_id.value >= count or part.block_id.value > self.next_block) {
                    return self.reject(.resync_mismatch);
                }
                if (part.block_id.value < self.next_block) return self.ack();

                try self.apply(epoch, part.block_id, &part.data);
                self.next_block += 1;
            },

            .resync_end => |end| {
                const session = self.session orelse return self.gap();
                if (session.baseline_seq != end.baseline_seq or self.next_block != count) {
                    return self.reject(.resync_mismatch);
                }
                if (!std.mem.eql(u8, &session.logical_digest, &end.logical_digest)) {
                    return self.reject(.resync_mismatch);
                }
                const digest = try self.volume.logicalDigest();
                if (!std.mem.eql(u8, &digest, &end.logical_digest)) {
                    return self.reject(.resync_mismatch);
                }

                _ = try self.volume.flushWithEpoch(epoch);
                try self.publish(end.baseline_seq, .complete);
                self.session = null;
            },
            else => unreachable,
        }
        return self.ack();
    }

    pub fn logicalDigest(self: *const Follower) ![32]u8 {
        if (self.failed) return error.RecoveryRequired;
        if (self.needs_resync) return error.ResyncRequired;
        return self.volume.logicalDigest();
    }
};

pub const Frontiers = struct {
    local_accepted: u64,
    local_durable: u64,
    replica_received: u64,
    replica_durable: u64,
    effective_durable: u64,
};

pub const Primary = struct {
    pub const Config = struct {
        owner: types.NodeId,
        epoch: Epoch,
        mode: DurabilityMode,
        authority: ?*const Authority = null,
        link: ?Link = null,
        max_gap_entries: usize = 32,
        max_resync_rounds: usize = 2,
    };

    const Snapshot = struct {
        id: types.SnapshotId,
        baseline: u64,
        digest: [32]u8,
    };

    allocator: std.mem.Allocator,
    volume: *Volume,
    owner: types.NodeId,
    epoch: Epoch,
    mode: DurabilityMode,
    authority: ?*const Authority,
    link: ?Link,
    window: []?Wire.Append,
    max_resync_rounds: usize,
    replica_received_seq: u64 = 0,
    replica_durable_seq: u64 = 0,
    fenced: bool = false,
    cutover_pending: bool = false,
    snapshot: ?Snapshot = null,
    repairs: usize = 0,
    resyncs: usize = 0,

    const ReplicaCheck = enum { reject_replica, allow_promoted };

    pub fn init(allocator: std.mem.Allocator, volume: *Volume, config: Config) !Primary {
        return initInternal(allocator, volume, config, .reject_replica);
    }

    pub fn initPromoted(allocator: std.mem.Allocator, volume: *Volume, config: Config) !Primary {
        return initInternal(allocator, volume, config, .allow_promoted);
    }

    fn initInternal(
        allocator: std.mem.Allocator,
        volume: *Volume,
        config: Config,
        replica_check: ReplicaCheck,
    ) !Primary {
        if (config.owner.value == 0 or config.epoch.value == 0 or config.max_gap_entries == 0) {
            return error.InvalidConfig;
        }
        if (config.authority) |authority| {
            const valid_owner = authority.verify(
                volume.lab.geometry.volume_id,
                config.owner,
                config.epoch,
            );
            if (!valid_owner) return error.Fenced;
        }

        if (volume.manifest.record.requires_new_epoch and
            config.epoch.value == volume.writeEpoch().value)
        {
            return error.StaleEpoch;
        }
        if (replica_check == .reject_replica and try State.present(volume)) {
            return error.ResyncRequired;
        }

        const window = try allocator.alloc(?Wire.Append, config.max_gap_entries);
        errdefer allocator.free(window);

        @memset(window, null);
        try volume.adoptEpoch(config.epoch);

        return .{
            .allocator = allocator,
            .volume = volume,
            .owner = config.owner,
            .epoch = config.epoch,
            .mode = config.mode,
            .authority = config.authority,
            .link = config.link,
            .window = window,
            .max_resync_rounds = config.max_resync_rounds,
        };
    }

    pub fn deinit(self: *Primary) void {
        self.allocator.free(self.window);
    }

    fn id(self: *const Primary) VolumeId {
        return self.volume.lab.geometry.volume_id;
    }

    fn check(self: *Primary) !void {
        const auth_revoked = if (self.authority) |authority|
            !authority.verify(self.id(), self.owner, self.epoch)
        else
            false;
        if (self.fenced or self.epoch.value != self.volume.writeEpoch().value or auth_revoked) {
            self.fenced = true;
            return error.Fenced;
        }
        if (self.volume.state != .healthy) return error.RecoveryRequired;
        if (self.cutover_pending) return error.CutoverInProgress;
    }

    pub fn frontiers(self: *const Primary) Frontiers {
        std.debug.assert(self.replica_durable_seq <= self.replica_received_seq);
        const local = self.volume.frontiers();
        return .{
            .local_accepted = local.accepted.value,
            .local_durable = local.durable.value,
            .replica_received = self.replica_received_seq,
            .replica_durable = self.replica_durable_seq,
            .effective_durable = switch (self.mode) {
                .local => local.durable.value,
                .local_plus_one => @min(local.durable.value, self.replica_durable_seq),
            },
        };
    }

    fn append(self: *Primary, block: BlockId, data: ?*const Block) !u64 {
        try self.check();
        const seq = if (data) |bytes|
            try self.volume.writeWithEpoch(self.epoch, block, bytes)
        else
            try self.volume.discardWithEpoch(self.epoch, block);

        self.window[seq.value % self.window.len] = .{
            .volume_id = self.id(),
            .epoch = self.epoch,
            .seq = seq.value,
            .block_id = block,
            .kind = if (data != null) .write else .discard,
            .data = if (data) |bytes| bytes.* else null,
        };
        return seq.value;
    }

    pub fn write(self: *Primary, block: BlockId, data: *const Block) !u64 {
        return self.append(block, data);
    }

    pub fn discard(self: *Primary, block: BlockId) !u64 {
        return self.append(block, null);
    }

    pub fn fuaWrite(self: *Primary, block: BlockId, data: *const Block) !u64 {
        _ = try self.write(block, data);
        return self.flush();
    }

    pub fn flush(self: *Primary) !u64 {
        try self.check();
        if (self.mode == .local_plus_one) return self.syncReplica();
        return (try self.volume.flushWithEpoch(self.epoch)).value;
    }

    fn send(self: *Primary, request: *const Message) !Message {
        try self.check();
        const link = self.link orelse return error.ReplicaUnavailable;
        const reply = link.request(request) catch return error.ReplicaUnavailable;
        try self.check();
        if (!std.mem.eql(u8, &reply.volumeId(), &self.id())) return error.WrongVolume;
        if (reply == .reject) {
            switch (reply.reject.reason) {
                .stale_epoch => {
                    self.fenced = true;
                    return error.Fenced;
                },
                .wrong_volume => return error.WrongVolume,
                .recovery_required => return error.RecoveryRequired,
                .invalid_sequence => return error.InvalidSequence,
                .resync_mismatch => return error.ResyncMismatch,
            }
        }
        if (reply.writeEpoch().value != self.epoch.value) return error.InvalidReply;

        switch (reply) {
            inline .ack, .gap => |progress| {
                if (progress.durable_seq > progress.received_seq or progress.received_seq > self.volume.frontiers().durable.value)
                    return error.InvalidReply;
                self.replica_received_seq = progress.received_seq;
                self.replica_durable_seq = progress.durable_seq;
            },
            else => return error.InvalidReply,
        }
        return reply;
    }

    fn retained(self: *const Primary, seq: u64) bool {
        const slot = &self.window[seq % self.window.len];
        return slot.* != null and slot.*.?.seq == seq;
    }

    fn shipRange(self: *Primary, start: u64, target: u64) !void {
        var seq = start;
        while (seq <= target) {
            if (!self.retained(seq)) return error.ResyncRequired;
            const reply = try self.send(&.{ .append = self.window[seq % self.window.len].? });
            if (reply == .gap) return error.ResyncRequired;
            if (reply.ack.received_seq < seq) return error.InvalidReply;
            if (reply.ack.received_seq >= target) return;
            seq = reply.ack.received_seq + 1;
        }
    }

    pub fn ship(self: *Primary) !void {
        try self.check();
        if (self.snapshot != null) return error.ResyncInProgress;
        const target = (try self.volume.flushWithEpoch(self.epoch)).value;
        if (self.replica_received_seq < target)
            try self.shipRange(self.replica_received_seq + 1, target);
    }

    fn requestFlush(self: *Primary, target: u64) !?Wire.Gap {
        const reply = try self.send(&.{ .flush = .{
            .volume_id = self.id(),
            .epoch = self.epoch,
            .target_seq = target,
        } });
        if (reply == .gap) {
            const gap = reply.gap;
            if (gap.expected_seq != gap.received_seq +| 1 or (!gap.needs_resync and gap.received_seq >= target))
                return error.InvalidReply;
            return gap;
        }
        if (reply.ack.durable_seq < target) return error.ReplicaUnavailable;
        return null;
    }

    pub fn syncReplica(self: *Primary) !u64 {
        try self.check();
        if (self.snapshot != null) return error.ResyncInProgress;
        const target = (try self.volume.flushWithEpoch(self.epoch)).value;
        const gap = try self.requestFlush(target) orelse return target;
        if (!gap.needs_resync and self.retained(gap.expected_seq)) {
            self.repairs += 1;
            self.shipRange(gap.expected_seq, target) catch |err| switch (err) {
                error.ResyncRequired => {},
                else => return err,
            };
            if (try self.requestFlush(target) == null) return target;
        }

        for (0..self.max_resync_rounds) |_| {
            try self.beginResync();
            return self.finishResync() catch |err| switch (err) {
                error.ResyncRequired => continue,
                else => return err,
            };
        }
        return error.ResyncBoundExceeded;
    }

    pub fn beginResync(self: *Primary) !void {
        try self.check();
        if (self.snapshot != null) return error.ResyncInProgress;
        if (self.max_resync_rounds == 0) return error.ResyncBoundExceeded;
        if (self.link == null) return error.ReplicaUnavailable;

        const snap = try self.volume.createSnapshotWithEpoch(self.epoch);
        const baseline = self.volume.frontiers().durable.value;
        const digest = self.volume.snapshotLogicalDigest(snap) catch |err| {
            try self.volume.deleteSnapshotWithEpoch(self.epoch, snap);
            return err;
        };
        self.snapshot = .{ .id = snap, .baseline = baseline, .digest = digest };
        self.resyncs += 1;
        self.replica_received_seq = 0;
        self.replica_durable_seq = 0;

        const response = self.send(&.{ .resync_begin = .{
            .volume_id = self.id(),
            .epoch = self.epoch,
            .baseline_seq = baseline,
            .block_count = self.volume.lab.geometry.block_count,
            .logical_digest = digest,
        } });
        if (response) |reply| {
            if (reply == .ack and reply.ack.received_seq == 0) return;
            try self.cancelResync();
            return error.InvalidReply;
        } else |err| {
            if (!self.fenced) try self.cancelResync();
            return err;
        }
    }

    pub fn cancelResync(self: *Primary) !void {
        try self.check();
        const snapshot = self.snapshot orelse return;
        try self.volume.deleteSnapshotWithEpoch(self.epoch, snapshot.id);
        self.snapshot = null;
    }

    fn stream(self: *Primary, snapshot: Snapshot) !void {
        for (0..self.volume.lab.geometry.block_count) |index| {
            const block: BlockId = .{ .value = index };
            var bytes: Block = undefined;
            try self.volume.readSnapshot(snapshot.id, block, &bytes);
            const reply = try self.send(&.{ .resync_block = .{
                .volume_id = self.id(),
                .epoch = self.epoch,
                .baseline_seq = snapshot.baseline,
                .block_id = block,
                .data = if (std.mem.allEqual(u8, &bytes, 0)) null else bytes,
            } });
            if (reply != .ack or reply.ack.received_seq != 0) return error.ResyncRequired;
        }

        const reply = try self.send(&.{ .resync_end = .{
            .volume_id = self.id(),
            .epoch = self.epoch,
            .baseline_seq = snapshot.baseline,
            .logical_digest = snapshot.digest,
        } });
        if (reply != .ack or reply.ack.durable_seq != snapshot.baseline or reply.ack.received_seq != snapshot.baseline)
            return error.ResyncRequired;
    }

    pub fn finishResync(self: *Primary) !u64 {
        try self.check();
        const snapshot = self.snapshot orelse return error.NoResync;
        const result = self.stream(snapshot);
        if (!self.fenced) try self.cancelResync();
        try result;

        const target = self.volume.frontiers().durable.value;
        if (target > snapshot.baseline) {
            if (target - snapshot.baseline > self.window.len) return error.ResyncBoundExceeded;
            try self.shipRange(snapshot.baseline + 1, target);
            if (try self.requestFlush(target) != null) return error.ResyncBoundExceeded;
        }
        return target;
    }
};
