const std = @import("std");
const types = @import("../engine/types.zig");
const Authority = @import("authority.zig");
const Volume = @import("../engine/volume.zig");
const Repl = @import("replication.zig");
const ReplicaState = @import("replica_state.zig");
const Migration = @This();

pub const Stage = enum { copying, ready, prepared, uncertain, fenced, completed, aborted };

pub const CutoverResult = struct {
    primary: Repl.Primary,
    lease: Authority.Lease,
    cutover_seq: u64,
    logical_digest: [32]u8,
};

source: *Repl.Primary,
target: *Repl.Follower,
authority: *Authority,
target_owner: types.NodeId,
stage: Stage = .copying,
cutover_seq: u64 = 0,

pub fn begin(source: *Repl.Primary, target: *Repl.Follower, authority: *Authority, target_owner: types.NodeId) !Migration {
    if (target_owner.value == 0 or target_owner.value == source.owner.value) return error.InvalidOwner;
    if (source.volume == target.volume) return error.InvalidTarget;
    const geometry = source.volume.lab.geometry;
    const destination = target.volume.lab.geometry;
    if (!std.mem.eql(u8, &geometry.volume_id, &destination.volume_id)) return error.WrongVolume;
    if (geometry.block_count != destination.block_count) return error.GeometryMismatch;

    if (source.authority != null and source.authority != authority) return error.WrongAuthority;
    if (source.fenced or !authority.verify(geometry.volume_id, source.owner, source.epoch)) {
        source.fenced = true;
        return error.Fenced;
    }

    source.authority = authority;
    try source.beginResync();

    return .{ .source = source, .target = target, .authority = authority, .target_owner = target_owner };
}

pub fn finishBaseline(self: *Migration) !void {
    if (self.stage != .copying) return error.InvalidStage;
    _ = self.source.finishResync() catch |err| {
        if (self.source.snapshot == null) self.stage = .aborted;
        return err;
    };
    self.stage = .ready;
}

pub fn catchUp(self: *Migration) !void {
    if (self.stage != .ready) return error.InvalidStage;
    _ = try self.source.syncReplica();
}

pub fn prepareCutover(self: *Migration) !void {
    if (self.stage != .ready) return error.InvalidStage;
    self.cutover_seq = try self.source.syncReplica();
    self.source.cutover_pending = true;
    self.stage = .prepared;
}

fn verify(self: *const Migration) ![32]u8 {
    const source = self.source;
    const target = self.target;
    const id = source.volume.lab.geometry.volume_id;
    if (source.fenced or !self.authority.verify(id, source.owner, source.epoch) or
        source.volume.writeEpoch().value != source.epoch.value)
    {
        source.fenced = true;
        return error.Fenced;
    }

    if (source.volume.state != .healthy or target.volume.state != .healthy or target.failed)
        return error.RecoveryRequired;

    const local = source.volume.frontiers();
    const remote = target.volume.frontiers();
    if (!source.cutover_pending or local.accepted.value != self.cutover_seq or local.durable.value != self.cutover_seq or
        target.received_seq != self.cutover_seq or target.durable_seq != self.cutover_seq or
        target.volume.writeEpoch().value != source.epoch.value or remote.accepted.value != remote.durable.value)
        return error.FrontierMismatch;

    const digest = try source.volume.logicalDigest();
    const copy = target.logicalDigest() catch |err| switch (err) {
        error.Corrupt => return error.DigestMismatch,
        else => return err,
    };
    if (!std.mem.eql(u8, &digest, &copy)) return error.DigestMismatch;
    return digest;
}

pub fn commitCutover(
    self: *Migration,
    allocator: std.mem.Allocator,
    mode: Repl.DurabilityMode,
    link: ?Repl.Link,
) !CutoverResult {
    if (self.stage != .prepared) return error.InvalidStage;
    if (self.target.serving) return error.TargetBusy;

    defer self.source.cutover_pending = false;
    errdefer if (self.stage == .prepared) {
        self.stage = if (self.source.fenced) .fenced else .ready;
    };

    const digest = try self.verify();
    const id = self.source.volume.lab.geometry.volume_id;
    const lease = self.authority.takeover(id, self.source.owner, self.target_owner) catch |err| {
        if (self.authority.failed) {
            self.source.fenced = true;
            self.stage = .uncertain;
        }
        return err;
    };
    self.source.fenced = true;
    self.stage = .fenced;
    self.target.failed = true;

    const primary = try completePromotion(allocator, self.target.volume, self.authority, self.target_owner, mode, link);
    self.stage = .completed;
    return .{ .primary = primary, .lease = lease, .cutover_seq = self.cutover_seq, .logical_digest = digest };
}

pub fn cutover(
    self: *Migration,
    allocator: std.mem.Allocator,
    mode: Repl.DurabilityMode,
    link: ?Repl.Link,
) !CutoverResult {
    if (self.target.serving) return error.TargetBusy;
    try self.prepareCutover();
    return self.commitCutover(allocator, mode, link);
}

pub fn completePromotion(
    allocator: std.mem.Allocator,
    target_volume: *Volume,
    authority: *Authority,
    target_owner: types.NodeId,
    mode: Repl.DurabilityMode,
    link: ?Repl.Link,
) !Repl.Primary {
    const lease = authority.current(target_volume.lab.geometry.volume_id) orelse return error.Fenced;
    if (lease.owner.value != target_owner.value) return error.Fenced;

    try ReplicaState.promote(target_volume, lease.epoch);
    return Repl.Primary.initPromoted(allocator, target_volume, .{
        .owner = target_owner,
        .epoch = lease.epoch,
        .authority = authority,
        .mode = mode,
        .link = link,
    });
}

pub fn abort(self: *Migration) !void {
    switch (self.stage) {
        .uncertain, .fenced, .completed => return error.InvalidStage,
        .aborted => return,
        .copying => try self.source.cancelResync(),
        .prepared => self.source.cutover_pending = false,
        .ready => {},
    }
    self.stage = .aborted;
}
