const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const types = @import("../engine/types.zig");
const Volume = @import("../engine/volume.zig");
const Lab = @import("../engine/lab.zig");
const SimStorage = @import("../engine/storage_sim.zig");
const Reference = @import("../engine/reference.zig");
const Authority = @import("authority.zig");
const Repl = @import("replication.zig");
const Message = Repl.Message;
const Follower = Repl.Follower;
const Primary = Repl.Primary;

const id: types.VolumeId = @splat(18);
const geometry: Lab.Geometry = .{ .volume_id = id, .block_count = 4, .segment_max_bytes = 16384 };
const owner: types.NodeId = .{ .value = 1 };
const first: types.BlockId = .{ .value = 0 };
const epoch: types.WriteEpoch = .{ .value = 1 };
const bytes: types.Block = @splat(59);

const Machine = struct {
    disk: SimStorage,
    volume: ?*Volume = null,

    fn init(self: *Machine, seed: u64) !void {
        self.* = .{ .disk = SimStorage.init(allocator, seed) };
        errdefer self.disk.deinit();
        self.disk.reorder_on_crash = true;
        self.volume = try Volume.init(allocator, self.disk.storage(), geometry);
    }

    fn deinit(self: *Machine) void {
        if (self.volume) |volume| volume.close() catch @panic("close failed");
        self.disk.deinit();
    }

    fn restart(self: *Machine) !*Volume {
        self.disk.crash();
        const old = self.volume.?;
        self.volume = null;
        try testing.expectError(error.InvalidHandle, old.close());
        self.volume = try Volume.open(allocator, self.disk.storage());
        return self.volume.?;
    }
};

pub const SimNetwork = struct {
    const Fault = enum { online, partition, drop, lose_ack, duplicate, delay };

    follower: *Follower,
    fault: Fault = .online,
    pending: ?Message = null,
    crash_block: ?u64 = null,
    forget_session: bool = false,
    reordered: bool = false,
    duplicated: bool = false,

    pub fn link(self: *SimNetwork) Repl.Link {
        return .{ .context = self, .exchange = exchange };
    }

    fn exchange(ctx: *anyopaque, message: *const Message) !Message {
        const self: *SimNetwork = @ptrCast(@alignCast(ctx));
        const fault = self.fault;
        if (fault == .partition) return error.Disconnected;
        self.fault = .online;

        if (fault == .drop) return error.Dropped;
        if (fault == .delay) {
            self.pending = message.*;
            return error.Timeout;
        }

        if (self.forget_session and message.* == .resync_block) {
            self.follower.* = try Follower.open(self.follower.volume);
        }
        const reply = self.follower.handle(message);
        if (self.pending) |*packet| {
            const delayed = self.follower.handle(packet);
            self.reordered = reply == .gap and delayed == .ack;
            self.pending = null;
        }
        if (fault == .duplicate) {
            const duplicate = self.follower.handle(message);
            self.duplicated = std.meta.eql(reply, duplicate);
            return duplicate;
        }
        if (fault == .lose_ack) return error.Timeout;

        if (message.* == .resync_block and self.crash_block == message.resync_block.block_id.value) {
            self.fault = .partition;
            self.crash_block = null;
            return error.Disconnected;
        }
        return reply;
    }
};

fn checkProgress(p: *const Primary, f: *const Follower, model: *const Reference) !void {
    const progress = p.frontiers();
    try testing.expectEqual(model.accepted_seq, progress.local_accepted);
    try testing.expectEqual(model.durable_seq, progress.local_durable);
    try testing.expect(progress.replica_durable <= progress.replica_received);
    try testing.expect(progress.replica_received <= progress.local_accepted);
    try testing.expect(f.durable_seq <= f.received_seq and f.received_seq <= progress.local_accepted);
    const expected = if (p.mode == .local) progress.local_durable else @min(progress.local_durable, progress.replica_durable);
    try testing.expectEqual(expected, progress.effective_durable);
    try testing.expectEqual(model.logicalDigest(), try p.volume.logicalDigest());
}

fn checkParity(p: *const Primary, f: *const Follower, model: *const Reference) !void {
    try checkProgress(p, f, model);
    try testing.expectEqual(model.durable_seq, f.durable_seq);
    try testing.expectEqual(model.durable_seq, p.frontiers().replica_durable);
    try testing.expectEqual(model.logicalDigest(), try f.logicalDigest());
}

fn mutate(random: std.Random, p: *Primary, model: *Reference) !void {
    const block: types.BlockId = .{ .value = random.uintLessThan(u64, geometry.block_count) };
    if (random.boolean()) {
        const data: types.Block = @splat(random.int(u8));
        try testing.expectEqual(try model.write(block.value, &data), try p.write(block, &data));
    } else {
        try testing.expectEqual(try model.discard(block.value), try p.discard(block));
    }
}

fn runSeed(seed: u64) ![32]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var control = SimStorage.init(allocator, random.int(u64));
    defer control.deinit();
    var authority = try Authority.init(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const lease = try authority.acquire(id, owner);

    var source: Machine = undefined;
    try source.init(random.int(u64));
    defer source.deinit();
    var target: Machine = undefined;
    try target.init(random.int(u64));
    defer target.deinit();
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();

    var follower = try Follower.open(target.volume.?);
    var net: SimNetwork = .{ .follower = &follower };
    const config: Primary.Config = .{
        .authority = &authority,
        .owner = owner,
        .epoch = lease.epoch,
        .mode = .local_plus_one,
        .max_gap_entries = 2,
        .link = net.link(),
    };
    var p = try Primary.init(allocator, source.volume.?, config);
    defer p.deinit();

    try testing.expectEqual(try model.fuaWrite(0, &bytes), try p.fuaWrite(first, &bytes));
    try checkParity(&p, &follower, &model);

    var schedule = [_]SimNetwork.Fault{ .delay, .duplicate, .lose_ack, .drop, .online };
    random.shuffle(SimNetwork.Fault, &schedule);
    for (schedule) |fault| {
        try mutate(random, &p, &model);
        try checkProgress(&p, &follower, &model);
        _ = model.flush();
        net.fault = fault;
        switch (fault) {
            .duplicate, .online => try p.ship(),
            else => try testing.expectError(error.ReplicaUnavailable, p.ship()),
        }
        try checkProgress(&p, &follower, &model);
        try testing.expectEqual(model.durable_seq - 1, follower.durable_seq);

        if (fault == .online) {
            try testing.expectEqual(model.durable_seq, follower.received_seq);
            follower = try Follower.open(try target.restart());
            try testing.expectEqual(model.durable_seq - 1, follower.received_seq);
            try checkProgress(&p, &follower, &model);
        }

        try testing.expectEqual(model.durable_seq, try p.flush());
        try checkParity(&p, &follower, &model);
    }
    try testing.expect(net.reordered and net.duplicated and p.repairs > 0);
    try testing.expectEqual(model.durable_seq, follower.volume.frontiers().durable.value);

    net.fault = .partition;
    const previous = model.durable_seq;
    try testing.expectError(error.ReplicaUnavailable, p.fuaWrite(first, &bytes));
    _ = try model.fuaWrite(0, &bytes);
    try testing.expectEqual(previous, p.frontiers().effective_durable);
    try checkProgress(&p, &follower, &model);

    p.mode = .local;
    for (0..random.intRangeAtMost(usize, 2, 5)) |_| {
        try mutate(random, &p, &model);
        try testing.expectEqual(model.flush(), try p.flush());
        try checkProgress(&p, &follower, &model);
    }
    try testing.expectEqual(try model.discard(0), try p.discard(first));
    try testing.expectEqual(model.flush(), try p.flush());
    try testing.expectEqual(previous, follower.durable_seq);

    net.fault = .online;
    net.crash_block = random.uintLessThan(u64, geometry.block_count - 1);
    p.mode = .local_plus_one;
    try testing.expectError(error.ReplicaUnavailable, p.flush());
    follower = try Follower.open(try target.restart());
    try testing.expect(follower.needs_resync);
    try testing.expectEqual(0, follower.durable_seq);
    try testing.expectError(error.ResyncRequired, follower.logicalDigest());
    try checkProgress(&p, &follower, &model);
    net.fault = .online;
    try testing.expectEqual(model.durable_seq, try p.flush());
    try testing.expectEqual(2, p.resyncs);
    try checkParity(&p, &follower, &model);

    try p.beginResync();
    for (0..random.intRangeAtMost(usize, 1, 2)) |_| {
        try mutate(random, &p, &model);
        try checkProgress(&p, &follower, &model);
    }
    try testing.expectEqual(model.flush(), try p.finishResync());
    try checkParity(&p, &follower, &model);

    try p.beginResync();
    for (0..3) |_| try mutate(random, &p, &model);
    try testing.expectError(error.ResyncBoundExceeded, p.finishResync());
    _ = model.flush();
    try testing.expectEqual(0, p.volume.snapshotCount());
    try checkProgress(&p, &follower, &model);
    try testing.expect(p.frontiers().effective_durable < model.durable_seq);

    try mutate(random, &p, &model);
    model.crash();
    const restarted = try Primary.init(allocator, try source.restart(), config);
    p.deinit();
    p = restarted;
    try checkProgress(&p, &follower, &model);
    try testing.expectEqual(model.durable_seq, try p.flush());
    try testing.expectEqual(1, p.resyncs);
    try checkParity(&p, &follower, &model);

    const next = try authority.takeover(id, owner, .{ .value = 2 });
    try testing.expectError(error.Fenced, p.write(first, &bytes));
    try testing.expectError(error.Fenced, p.flush());
    try testing.expect(p.fenced);
    var updated = config;
    updated.epoch = next.epoch;
    updated.owner = next.owner;
    var successor = try Primary.init(allocator, p.volume, updated);
    defer successor.deinit();
    try testing.expectEqual(model.durable_seq, try successor.flush());
    try checkParity(&successor, &follower, &model);

    follower = try Follower.open(try target.restart());
    const stale: Message = .{ .append = .{
        .volume_id = id,
        .epoch = lease.epoch,
        .seq = model.durable_seq + 1,
        .block_id = first,
        .kind = .write,
        .data = bytes,
    } };
    const rejected = try net.link().request(&stale);
    try testing.expectEqual(.stale_epoch, rejected.reject.reason);
    try testing.expectEqual(next.epoch, rejected.reject.current_epoch);
    try testing.expectEqual(model.durable_seq, follower.received_seq);
    try checkParity(&successor, &follower, &model);
    return follower.logicalDigest();
}

test "seeded replication with packet faults, resync, restart and takeover" {
    for (0..24) |seed| {
        errdefer std.debug.print("replication seed {d}\n", .{seed});
        const digest = try runSeed(seed);
        if (seed == 7) try testing.expectEqual(digest, try runSeed(seed));
    }
}

fn append(seq: u64) Message {
    return .{ .append = .{
        .volume_id = id,
        .epoch = epoch,
        .seq = seq,
        .kind = .write,
        .block_id = first,
        .data = bytes,
    } };
}

fn flush(seq: u64) Message {
    return .{ .flush = .{ .volume_id = id, .epoch = epoch, .target_seq = seq } };
}

fn begin(digest: [32]u8) Message {
    return .{ .resync_begin = .{
        .volume_id = id,
        .epoch = epoch,
        .baseline_seq = 2,
        .block_count = geometry.block_count,
        .logical_digest = digest,
    } };
}

fn sendBlocks(follower: *Follower) !void {
    for (0..geometry.block_count) |index| {
        const part: Message = .{ .resync_block = .{
            .volume_id = id,
            .epoch = epoch,
            .baseline_seq = 2,
            .block_id = .{ .value = index },
            .data = if (index == 1) bytes else null,
        } };
        try testing.expectEqual(0, follower.handle(&part).ack.durable_seq);
    }
}

fn end(digest: [32]u8) Message {
    return .{ .resync_end = .{ .volume_id = id, .epoch = epoch, .baseline_seq = 2, .logical_digest = digest } };
}

const Transition = enum { flush, begin, end };

fn interrupt(transition: Transition, step: u64, tear: bool) !bool {
    var target: Machine = undefined;
    try target.init(step);
    defer target.deinit();
    var f = try Follower.open(target.volume.?);
    try testing.expectEqual(1, f.handle(&append(1)).ack.received_seq);

    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();
    _ = try model.fuaWrite(0, &bytes);
    const previous = model.logicalDigest();
    if (transition != .flush) {
        try testing.expectEqual(1, f.handle(&flush(1)).ack.durable_seq);
        _ = try model.discard(0);
        _ = try model.fuaWrite(1, &bytes);
    }
    const digest = model.logicalDigest();
    if (transition == .end) {
        try testing.expectEqual(0, f.handle(&begin(digest)).ack.durable_seq);
        try sendBlocks(&f);
    }

    const request = switch (transition) {
        .flush => flush(1),
        .begin => begin(digest),
        .end => end(digest),
    };
    const disk = &target.disk;
    if (tear) {
        disk.tear_at = disk.step + step;
    } else {
        disk.crash_at = disk.step + step;
    }
    const result = f.handle(&request);
    disk.crash_at = null;
    disk.tear_at = null;
    const complete = result == .ack;
    if (!complete) try testing.expectEqual(.recovery_required, result.reject.reason);

    f = try Follower.open(try target.restart());

    switch (transition) {
        .flush => {
            if (!complete) {
                try testing.expectEqual(0, f.durable_seq);
                try testing.expectEqual(1, f.handle(&append(1)).ack.received_seq);
                try testing.expectEqual(1, f.handle(&flush(1)).ack.durable_seq);
            }
            try testing.expectEqual(1, f.durable_seq);
            try testing.expectEqual(digest, try f.logicalDigest());
        },

        .begin, .end => {
            if (transition == .begin and !complete) {
                try testing.expectEqual(1, f.durable_seq);
                try testing.expectEqual(previous, try f.logicalDigest());
            } else if (transition == .end and complete) {
                try testing.expectEqual(2, f.durable_seq);
                try testing.expectEqual(digest, try f.logicalDigest());
            } else {
                try testing.expectError(error.ResyncRequired, f.logicalDigest());
                try testing.expectEqual(0, f.durable_seq);
                try testing.expect(f.handle(&append(1)).gap.needs_resync);
                try testing.expect(f.handle(&flush(0)).gap.needs_resync);

                try testing.expectEqual(0, f.handle(&begin(digest)).ack.durable_seq);
                try sendBlocks(&f);
                try testing.expectEqual(2, f.handle(&end(digest)).ack.durable_seq);
                try testing.expectEqual(digest, try f.logicalDigest());
            }
        },
    }

    return complete;
}

test "replication crashes at every flush, resync begin and end I/O and tears every write" {
    for ([_]Transition{ .flush, .begin, .end }) |transition| {
        var step: u64 = 1;
        var torn: usize = 0;
        while (!try interrupt(transition, step, false)) : (step += 1) {
            if (!try interrupt(transition, step, true)) torn += 1;
        }
        try testing.expect(torn > 0);
    }
}

test "invalid traffic, higher epoch with buffered data, digest mismatch and corrupt metadata" {
    var target: Machine = undefined;
    try target.init(14);
    defer target.deinit();
    var f = try Follower.open(target.volume.?);
    var wrong = append(1);
    wrong.append.volume_id[5] ^= 1;
    try testing.expectEqual(.wrong_volume, f.handle(&wrong).reject.reason);
    try testing.expectEqual(0, f.volume.writeEpoch().value);

    try testing.expectEqual(.invalid_sequence, f.handle(&append(0)).reject.reason);
    try testing.expectEqual(1, f.handle(&append(2)).gap.expected_seq);
    try testing.expectEqual(0, f.volume.frontiers().accepted.value);
    try testing.expectEqual(1, f.handle(&append(1)).ack.received_seq);

    var higher = flush(1);
    higher.flush.epoch.value += 1;
    try testing.expectEqual(.recovery_required, f.handle(&higher).reject.reason);
    try testing.expectEqual(.recovery_required, f.handle(&flush(1)).reject.reason);
    f = try Follower.open(try target.restart());
    try testing.expectEqual(0, f.volume.frontiers().durable.value);
    try testing.expectEqual(0, f.durable_seq);

    const wrong_digest: [32]u8 = @splat(1);
    try testing.expectEqual(0, f.handle(&begin(wrong_digest)).ack.durable_seq);
    try testing.expectEqual(.resync_mismatch, f.handle(&end(wrong_digest)).reject.reason);
    try sendBlocks(&f);
    try testing.expectEqual(.resync_mismatch, f.handle(&end(wrong_digest)).reject.reason);
    try testing.expectError(error.ResyncRequired, f.logicalDigest());
    try testing.expectEqual(0, f.volume.frontiers().durable.value);

    f = try Follower.open(try target.restart());
    try testing.expect(f.handle(&higher).gap.needs_resync);
    try testing.expectEqual(.stale_epoch, f.handle(&append(1)).reject.reason);
    try target.disk.corrupt("replica.mf", 32, 1);
    try testing.expectError(error.Corrupt, Follower.open(try target.restart()));
}

test "LocalPlusOne fails closed on follower sync failure until restart and replay" {
    var source: Machine = undefined;
    try source.init(50);
    defer source.deinit();
    var target: Machine = undefined;
    try target.init(52);
    defer target.deinit();
    var f = try Follower.open(target.volume.?);
    var network: SimNetwork = .{ .follower = &f };
    var p = try Primary.init(allocator, source.volume.?, .{
        .owner = owner,
        .epoch = epoch,
        .mode = .local_plus_one,
        .link = network.link(),
    });
    defer p.deinit();

    _ = try p.write(first, &bytes);
    try p.ship();
    target.disk.fail_sync_at = target.disk.step + 1;
    try testing.expectError(error.RecoveryRequired, p.flush());
    try testing.expectEqual(0, p.frontiers().effective_durable);
    try testing.expectError(error.RecoveryRequired, p.flush());
    f = try Follower.open(try target.restart());
    try testing.expectEqual(1, try p.flush());
    try testing.expectEqual(try p.volume.logicalDigest(), try f.logicalDigest());
}

test "repeated resync session loss stops at the round limit and releases snapshots" {
    var source: Machine = undefined;
    try source.init(63);
    defer source.deinit();
    var target: Machine = undefined;
    try target.init(65);
    defer target.deinit();
    var f = try Follower.open(target.volume.?);
    var network: SimNetwork = .{ .follower = &f, .forget_session = true };
    var p = try Primary.init(allocator, source.volume.?, .{
        .owner = owner,
        .epoch = epoch,
        .mode = .local_plus_one,
        .link = network.link(),
        .max_gap_entries = 1,
        .max_resync_rounds = 2,
    });
    defer p.deinit();

    _ = try p.write(first, &bytes);
    _ = try p.write(first, &bytes);
    try testing.expectError(error.ResyncBoundExceeded, p.flush());
    try testing.expectEqual(2, p.resyncs);
    try testing.expectEqual(0, p.volume.snapshotCount());
    try testing.expectEqual(0, p.frontiers().effective_durable);
    try testing.expectError(error.ResyncRequired, f.logicalDigest());

    network.forget_session = false;
    try testing.expectEqual(2, try p.flush());
    try testing.expectEqual(try p.volume.logicalDigest(), try f.logicalDigest());
}

test "a zero marker after a failed first publication cannot hide old data at takeover" {
    var target: Machine = undefined;
    try target.init(71);
    defer target.deinit();
    var f = try Follower.open(target.volume.?);
    try testing.expectEqual(1, f.handle(&append(1)).ack.received_seq);

    target.disk.byte_limit = 0;
    try testing.expectEqual(.recovery_required, f.handle(&flush(1)).reject.reason);
    target.disk.byte_limit = null;
    f = try Follower.open(try target.restart());
    try testing.expectEqual(1, f.volume.frontiers().durable.value);
    try testing.expectEqual(0, f.durable_seq);

    var takeover = flush(0);
    takeover.flush.epoch.value += 1;
    const reply = f.handle(&takeover);
    try testing.expect(reply == .gap and reply.gap.needs_resync);
    f = try Follower.open(try target.restart());
    try testing.expectError(error.ResyncRequired, f.logicalDigest());
    try testing.expectEqual(.stale_epoch, f.handle(&append(1)).reject.reason);
}

test "restoring a compressed log fences the old primary epoch before LocalPlusOne can reuse an ACK" {
    const Backup = @import("../backup/backup.zig");
    const Local = @import("../backup/object_store.zig").LocalObjectStore;
    var source: Machine = undefined;
    try source.init(410);
    defer source.deinit();
    var replica: Machine = undefined;
    try replica.init(411);
    defer replica.deinit();
    var objects = SimStorage.init(allocator, 412);
    defer objects.deinit();
    var local = try Local.init(allocator, objects.storage());
    defer local.close() catch @panic("close failed");
    var leases = SimStorage.init(allocator, 413);
    defer leases.deinit();
    var authority = try Authority.init(allocator, leases.storage());
    defer authority.close() catch @panic("close failed");

    var follower = try Follower.open(replica.volume.?);
    var network = SimNetwork{ .follower = &follower };
    var config = Primary.Config{
        .owner = owner,
        .epoch = (try authority.acquire(id, owner)).epoch,
        .authority = &authority,
        .link = network.link(),
        .mode = .local_plus_one,
    };
    const backup_id = Backup.BackupId{ .value = 1 };
    {
        var primary = try Primary.init(allocator, source.volume.?, config);
        defer primary.deinit();
        _ = try primary.write(first, &bytes);
        try testing.expectEqual(2, try primary.fuaWrite(first, &bytes));
        var job = try Backup.begin(allocator, primary.volume, local.store(), backup_id, config.epoch);
        defer job.abort() catch @panic("abort failed");
        try job.run();
    }
    {
        var restarted = try Primary.init(allocator, try source.restart(), config);
        defer restarted.deinit();
        try testing.expectEqual(2, try restarted.flush());
        try testing.expectEqual(0, restarted.resyncs);
    }

    var target = SimStorage.init(allocator, 414);
    defer target.deinit();
    const restored = try Backup.restore(allocator, target.storage(), local.store(), backup_id);
    try restored.close();
    const volume = try Volume.open(allocator, target.storage());
    defer volume.close() catch @panic("close failed");
    try testing.expectEqual(1, volume.frontiers().durable.value);
    try testing.expectEqual(2, follower.durable_seq);
    try testing.expectError(error.StaleEpoch, Primary.init(allocator, volume, config));

    config.epoch = (try authority.takeover(id, owner, owner)).epoch;
    var primary = try Primary.init(allocator, volume, config);
    defer primary.deinit();
    const replacement: types.Block = @splat(99);
    network.fault = .partition;
    try testing.expectError(error.ReplicaUnavailable, primary.fuaWrite(first, &replacement));
    network.fault = .online;
    try testing.expectEqual(2, try primary.flush());
    follower = try Follower.open(try replica.restart());
    var actual: types.Block = undefined;
    try follower.volume.read(first, &actual);
    try testing.expectEqualSlices(u8, &replacement, &actual);
}
