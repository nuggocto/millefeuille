const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const types = @import("../engine/types.zig");
const Authority = @import("authority.zig");
const Lab = @import("../engine/lab.zig");
const Volume = @import("../engine/volume.zig");
const Reference = @import("../engine/reference.zig");
const Segment = @import("../engine/segment.zig");
const Record = @import("../engine/record.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const SimStorage = @import("../engine/storage_sim.zig");
const Repl = @import("replication.zig");
const Transport = @import("repl_transport.zig");
const SimNetwork = @import("repl_dst.zig").SimNetwork;
const Migration = @import("migration.zig");

const id: types.VolumeId = @splat(35);
const geometry: Lab.Geometry = .{ .volume_id = id, .block_count = 8, .segment_max_bytes = 16384 };
const original: types.NodeId = .{ .value = 7 };
const destination: types.NodeId = .{ .value = 11 };
const first: types.BlockId = .{ .value = 0 };
const last: types.BlockId = .{ .value = 7 };
const a: types.Block = @splat('A');
const b: types.Block = @splat('B');

fn checkFenced(source: *Repl.Primary) !void {
    const progress = source.frontiers();
    try testing.expectError(error.Fenced, source.write(first, &b));
    try testing.expectError(error.Fenced, source.flush());
    try testing.expect(source.fenced);
    try testing.expectEqual(progress, source.frontiers());
}

fn checkOldLease(authority: *Authority, source: *Volume, target: *Volume, old: Authority.Lease) !void {
    try testing.expect(!authority.verify(id, old.owner, old.epoch));
    try testing.expectError(error.Fenced, Repl.Primary.init(allocator, source, .{
        .authority = authority,
        .owner = old.owner,
        .epoch = old.epoch,
        .mode = .local,
    }));
    try testing.expectError(error.StaleEpoch, target.writeWithEpoch(old.epoch, last, &a));
    try testing.expectError(error.StaleEpoch, target.flushWithEpoch(old.epoch));
}

fn write(p: *Repl.Primary, model: *Reference, block: types.BlockId, data: *const types.Block) !void {
    _ = try p.write(block, data);
    _ = try model.write(block.value, data);
}

fn discard(p: *Repl.Primary, model: *Reference, block: types.BlockId) !void {
    _ = try p.discard(block);
    _ = try model.discard(block.value);
}

test "online migration over Unix sockets verifies the logical image and reverses replication after restart" {
    var control_dir = testing.tmpDir(.{ .iterate = true });
    defer control_dir.cleanup();
    var source_dir = testing.tmpDir(.{ .iterate = true });
    defer source_dir.cleanup();
    var target_dir = testing.tmpDir(.{ .iterate = true });
    defer target_dir.cleanup();

    var control: PosixStorage = .{ .dir = control_dir.dir };
    var source: PosixStorage = .{ .dir = source_dir.dir };
    var target: PosixStorage = .{ .dir = target_dir.dir };
    var path_buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/migration.sock", .{control_dir.sub_path});
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();

    const old, const current = leases: {
        var authority = try Authority.init(allocator, control.storage());
        defer authority.close() catch @panic("close failed");
        const lease = try authority.acquire(id, original);
        const local = try Volume.init(allocator, source.storage(), geometry);
        defer local.close() catch @panic("close failed");
        const remote = try Volume.init(allocator, target.storage(), geometry);
        defer remote.close() catch @panic("close failed");

        var follower = try Repl.Follower.open(remote);
        var server: Transport.Server = .{};
        try server.start(testing.io, &follower, path);
        defer server.shutdown() catch @panic("shutdown failed");
        var client = try Transport.Client.connect(path);
        defer client.close();
        var primary = try Repl.Primary.init(allocator, local, .{
            .owner = original,
            .epoch = lease.epoch,
            .authority = &authority,
            .mode = .local,
            .link = client.link(),
        });
        defer primary.deinit();

        try write(&primary, &model, first, &a);
        try write(&primary, &model, last, &b);
        try write(&primary, &model, first, &b);
        try discard(&primary, &model, last);
        _ = try local.checkpointWithEpoch(lease.epoch);
        try testing.expect(try local.beginCompactionWithEpoch(lease.epoch, .{ .value = 1 }));
        try local.finishCompactionWithEpoch(lease.epoch);

        var migration = try Migration.begin(&primary, &follower, &authority, destination);
        try testing.expectEqual(1, local.snapshotCount());
        try write(&primary, &model, first, &a);
        try write(&primary, &model, last, &a);
        try migration.finishBaseline();
        try testing.expectEqual(0, local.snapshotCount());

        try discard(&primary, &model, first);
        try migration.catchUp();
        try write(&primary, &model, .{ .value = 4 }, &b);
        try migration.prepareCutover();
        try testing.expectError(error.CutoverInProgress, primary.write(first, &a));
        try testing.expectError(error.TargetBusy, migration.commitCutover(allocator, .local, null));
        client.close();
        try server.shutdown();

        var result = try migration.commitCutover(allocator, .local, null);
        defer result.primary.deinit();
        try testing.expectEqual(destination, result.lease.owner);
        try testing.expectEqual(lease.epoch.value + 1, result.lease.epoch.value);
        try testing.expectEqual(local.frontiers().durable.value, result.cutover_seq);
        try testing.expectEqual(follower.durable_seq, result.cutover_seq);
        try testing.expectEqual(model.logicalDigest(), result.logical_digest);
        try testing.expectEqual(model.logicalDigest(), try local.logicalDigest());
        try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());
        try testing.expect(!std.mem.eql(u8, &local.manifest.record.root_digest, &remote.manifest.record.root_digest));
        try testing.expectError(error.FileNotFound, target.storage().statPath("replica.mf"));
        try testing.expectError(error.InvalidStage, migration.abort());
        try checkFenced(&primary);

        _ = try result.primary.fuaWrite(first, &b);
        _ = try model.fuaWrite(0, &b);
        break :leases .{ lease, result.lease };
    };

    var authority = try Authority.open(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const local = try Volume.open(allocator, source.storage());
    defer local.close() catch @panic("close failed");
    const remote = try Volume.open(allocator, target.storage());
    defer remote.close() catch @panic("close failed");
    try testing.expectEqual(current, authority.current(id).?);
    try testing.expectEqual(current.epoch, remote.writeEpoch());
    try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());
    try testing.expectError(error.FileNotFound, target.storage().statPath("replica.mf"));
    try checkOldLease(&authority, local, remote, old);

    var follower = try Repl.Follower.open(local);
    var server: Transport.Server = .{};
    try server.start(testing.io, &follower, path);
    defer server.shutdown() catch @panic("shutdown failed");
    var client = try Transport.Client.connect(path);
    defer client.close();
    var promoted = try Repl.Primary.init(allocator, remote, .{
        .owner = destination,
        .epoch = current.epoch,
        .authority = &authority,
        .mode = .local_plus_one,
        .link = client.link(),
    });
    defer promoted.deinit();

    _ = try promoted.flush();
    try testing.expectEqual(1, promoted.resyncs);
    const stale = try client.link().request(&.{ .append = .{
        .volume_id = id,
        .epoch = old.epoch,
        .seq = promoted.frontiers().local_durable + 1,
        .kind = .write,
        .block_id = first,
        .data = a,
    } });
    try testing.expectEqual(.stale_epoch, stale.reject.reason);
    try testing.expectEqual(current.epoch, stale.reject.current_epoch);
    const seq = try promoted.fuaWrite(last, &b);
    _ = try model.fuaWrite(7, &b);
    try server.shutdown();
    try testing.expectEqual(seq, follower.durable_seq);
    try testing.expectEqual(seq, promoted.frontiers().effective_durable);
    try testing.expectEqual(model.logicalDigest(), try follower.logicalDigest());
    try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());
    try testing.expectError(error.FileNotFound, control.storage().statPath("migration.sock"));
}

fn mutate(random: std.Random, primary: *Repl.Primary, model: *Reference) !void {
    const count = random.intRangeAtMost(usize, 1, 4);
    for (0..count) |_| {
        const block: types.BlockId = .{ .value = random.uintLessThan(u64, geometry.block_count) };
        if (random.boolean()) {
            const data: types.Block = @splat(random.int(u8));
            try write(primary, model, block, &data);
        } else {
            try discard(primary, model, block);
        }
    }
}

fn checkAbort(migration: *Migration, model: *Reference) !void {
    try migration.abort();
    const p = migration.source;
    try testing.expect(!p.fenced);
    try testing.expect(migration.authority.verify(id, original, p.epoch));
    try testing.expectEqual(0, p.volume.snapshotCount());
    _ = try p.fuaWrite(last, &b);
    _ = try model.fuaWrite(last.value, &b);
    try testing.expectEqual(model.logicalDigest(), try p.volume.logicalDigest());
}

fn runSeed(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var control = SimStorage.init(allocator, random.int(u64));
    defer control.deinit();
    var source = SimStorage.init(allocator, random.int(u64));
    defer source.deinit();
    var target = SimStorage.init(allocator, random.int(u64));
    defer target.deinit();
    target.reorder_on_crash = true;

    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();
    var authority = try Authority.init(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const lease = try authority.acquire(id, original);
    const local = try Volume.init(allocator, source.storage(), geometry);
    defer local.close() catch @panic("close failed");
    var follower: Repl.Follower = undefined;
    var network: SimNetwork = .{ .follower = &follower };
    var primary = try Repl.Primary.init(allocator, local, .{
        .authority = &authority,
        .owner = original,
        .epoch = lease.epoch,
        .mode = .local,
        .link = network.link(),
    });
    defer primary.deinit();
    try mutate(random, &primary, &model);

    {
        const remote = try Volume.init(allocator, target.storage(), geometry);
        defer closeAfterCrash(remote);
        follower = try Repl.Follower.open(remote);
        try testing.expectError(error.InvalidOwner, Migration.begin(&primary, &follower, &authority, original));
        try testing.expectError(error.InvalidOwner, Migration.begin(&primary, &follower, &authority, .{ .value = 0 }));

        var cancelled = try Migration.begin(&primary, &follower, &authority, destination);
        try testing.expectError(error.ResyncRequired, Migration.completePromotion(allocator, remote, &authority, original, .local, null));
        try testing.expectError(error.InvalidStage, cancelled.prepareCutover());
        try testing.expectError(error.InvalidStage, cancelled.commitCutover(allocator, .local, null));
        try checkAbort(&cancelled, &model);

        var partition = try Migration.begin(&primary, &follower, &authority, destination);
        network.fault = .partition;
        try mutate(random, &primary, &model);
        try testing.expectError(error.ReplicaUnavailable, partition.finishBaseline());
        try checkAbort(&partition, &model);

        network.fault = .online;
        var interrupted = try Migration.begin(&primary, &follower, &authority, destination);
        network.crash_block = random.uintLessThan(u64, geometry.block_count - 1);
        try mutate(random, &primary, &model);
        try testing.expectError(error.ReplicaUnavailable, interrupted.finishBaseline());
        target.crash();
        try checkAbort(&interrupted, &model);
    }

    const remote = try Volume.open(allocator, target.storage());
    defer remote.close() catch @panic("close failed");
    follower = try Repl.Follower.open(remote);
    try testing.expectError(error.ResyncRequired, follower.logicalDigest());
    network.fault = .online;
    var migration = try Migration.begin(&primary, &follower, &authority, destination);
    try mutate(random, &primary, &model);
    try migration.finishBaseline();
    try testing.expectEqual(model.logicalDigest(), try follower.logicalDigest());

    var faults = [_]@TypeOf(network.fault){ .drop, .duplicate, .delay, .lose_ack };
    random.shuffle(@TypeOf(network.fault), &faults);
    for (faults) |fault| {
        try mutate(random, &primary, &model);
        network.fault = fault;
        if (fault != .duplicate) {
            try testing.expectError(error.ReplicaUnavailable, migration.catchUp());
            try mutate(random, &primary, &model);
        }
        try migration.catchUp();
        try testing.expectEqual(model.logicalDigest(), try follower.logicalDigest());
        try testing.expectEqual(local.frontiers().durable.value, follower.durable_seq);
    }
    try testing.expect(network.duplicated);

    try write(&primary, &model, first, &a);
    if (seed % 2 == 0) {
        try migration.prepareCutover();
        if (seed % 4 == 0) {
            _ = try remote.fuaWriteWithEpoch(lease.epoch, first, &b);
        } else {
            const location = (try remote.map.get(first)).?;
            const storage = target.storage();
            const file = try storage.openFile(&Segment.fileName(location.segment_id));
            defer storage.closeFile(file) catch @panic("close failed");
            try storage.writeAll(file, "X", location.offset + Record.header_size);
            try storage.fsyncFile(file);
        }
        try testing.expectError(error.DigestMismatch, migration.commitCutover(allocator, .local, null));
        try testing.expect(authority.verify(id, original, lease.epoch));
        try checkAbort(&migration, &model);
        return;
    }

    var result = try migration.cutover(allocator, .local, null);
    defer result.primary.deinit();
    try checkFenced(&primary);
    try testing.expectEqual(0, local.snapshotCount());
    try testing.expectEqual(model.logicalDigest(), result.logical_digest);
    try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());
    _ = try result.primary.fuaWrite(last, &a);
    _ = try model.fuaWrite(last.value, &a);
    try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());
}

test "migration under seeded packet faults, partition, target crash and digest mismatch" {
    for (0..16) |seed| {
        errdefer std.debug.print("migration seed {d}\n", .{seed});
        try runSeed(seed);
    }
}

fn closeAfterCrash(resource: anytype) void {
    resource.close() catch |err| if (err != error.InvalidHandle) {
        @panic("close failed");
    };
}

const Disk = enum { authority, target, cleanup_sync };
const Outcome = enum { original_owner, before_adoption, after_adoption, completed };

fn interruptCutover(which: Disk, step: u64) !Outcome {
    var control = SimStorage.init(allocator, step);
    defer control.deinit();
    var source = SimStorage.init(allocator, step + 1);
    defer source.deinit();
    var target = SimStorage.init(allocator, step + 2);
    defer target.deinit();
    control.reorder_on_crash = true;
    source.reorder_on_crash = true;
    target.reorder_on_crash = true;

    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();

    const old = before_crash: {
        var authority = try Authority.init(allocator, control.storage());
        defer closeAfterCrash(&authority);
        const lease = try authority.acquire(id, original);
        const local = try Volume.init(allocator, source.storage(), geometry);
        defer closeAfterCrash(local);
        const remote = try Volume.init(allocator, target.storage(), geometry);
        defer closeAfterCrash(remote);

        var follower = try Repl.Follower.open(remote);
        var network: SimNetwork = .{ .follower = &follower };
        var primary = try Repl.Primary.init(allocator, local, .{
            .owner = original,
            .epoch = lease.epoch,
            .authority = &authority,
            .mode = .local,
            .link = network.link(),
        });
        defer primary.deinit();
        try write(&primary, &model, first, &a);
        var migration = try Migration.begin(&primary, &follower, &authority, destination);
        try write(&primary, &model, last, &a);
        try migration.finishBaseline();
        _ = try primary.fuaWrite(first, &b);
        _ = try model.fuaWrite(0, &b);
        try migration.prepareCutover();

        const disk = if (which == .authority) &control else &target;
        if (which == .cleanup_sync) {
            disk.fail_sync_at = disk.step + step;
        } else {
            disk.crash_at = disk.step + step;
        }
        const result = migration.commitCutover(allocator, .local, null);
        disk.crash_at = null;
        if (result) |promotion| {
            var promoted = promotion.primary;
            defer promoted.deinit();
            try testing.expectEqual(model.logicalDigest(), try promoted.volume.logicalDigest());
            return .completed;
        } else |err| {
            if (which == .cleanup_sync) {
                try testing.expectEqual(error.RecoveryRequired, err);
                try testing.expectEqual(.recovery_required, remote.state);
                try testing.expectEqual(.fenced, migration.stage);
                try testing.expectEqual(lease.epoch.value + 1, remote.writeEpoch().value);
            } else {
                try testing.expectEqual(error.PowerLoss, err);
            }
        }

        if (migration.stage == .fenced or migration.stage == .uncertain) {
            try checkFenced(&primary);
            try testing.expectError(error.InvalidStage, migration.abort());
        } else {
            try testing.expect(authority.verify(id, original, lease.epoch));
            try testing.expect(!primary.fenced);
        }

        control.crash();
        source.crash();
        target.crash();
        break :before_crash lease;
    };

    var authority = try Authority.open(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const local = try Volume.open(allocator, source.storage());
    defer local.close() catch @panic("close failed");
    const remote = try Volume.open(allocator, target.storage());
    defer remote.close() catch @panic("close failed");
    try testing.expectEqual(model.logicalDigest(), try local.logicalDigest());
    try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());

    const current = authority.current(id) orelse return error.MissingLease;
    if (current.owner.value == original.value) {
        try testing.expectEqual(old, current);
        try testing.expectEqual(old.epoch, remote.writeEpoch());
        try testing.expectError(error.Fenced, Migration.completePromotion(allocator, remote, &authority, destination, .local, null));
        return .original_owner;
    }

    try testing.expectEqual(destination, current.owner);
    try testing.expectEqual(old.epoch.value + 1, current.epoch.value);
    try testing.expectError(error.Fenced, Migration.completePromotion(allocator, remote, &authority, original, .local, null));
    const adopted = current.epoch.value == remote.writeEpoch().value;
    {
        var promoted = try Migration.completePromotion(allocator, remote, &authority, destination, .local, null);
        defer promoted.deinit();
        try testing.expectEqual(current.epoch, promoted.epoch);
        try testing.expectEqual(model.logicalDigest(), try promoted.volume.logicalDigest());
        try checkOldLease(&authority, local, remote, old);
        try testing.expectError(error.FileNotFound, target.storage().statPath("replica.mf"));
    }

    var recovered = try Migration.completePromotion(allocator, remote, &authority, destination, .local, null);
    defer recovered.deinit();
    _ = try recovered.fuaWrite(last, &b);
    _ = try model.fuaWrite(last.value, &b);
    try testing.expectEqual(model.logicalDigest(), try remote.logicalDigest());
    try testing.expectEqual(current, authority.current(id).?);
    return if (adopted) .after_adoption else .before_adoption;
}

test "migration crashes at every authority and target I/O during cutover" {
    var before = false;
    var after = false;
    for ([_]Disk{ .authority, .target }) |disk| {
        var step: u64 = 1;
        while (true) : (step += 1) {
            errdefer std.debug.print("migration disk {s}, step {d}\n", .{ @tagName(disk), step });
            switch (try interruptCutover(disk, step)) {
                .original_owner => {},
                .before_adoption => before = true,
                .after_adoption => after = true,
                .completed => break,
            }
        }
        try testing.expect(step > 1);
        if (disk == .target) try testing.expectEqual(.after_adoption, try interruptCutover(.cleanup_sync, step - 1));
    }
    try testing.expect(before and after);
}

test "migration validates destination geometry and rechecks the exact source lease before takeover" {
    var control = SimStorage.init(allocator, 101);
    defer control.deinit();
    var source = SimStorage.init(allocator, 102);
    defer source.deinit();
    var authority = try Authority.init(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const lease = try authority.acquire(id, original);
    const local = try Volume.init(allocator, source.storage(), geometry);
    defer local.close() catch @panic("close failed");
    var primary = try Repl.Primary.init(allocator, local, .{
        .owner = original,
        .epoch = lease.epoch,
        .mode = .local,
    });
    defer primary.deinit();

    for (0..2) |index| {
        var other = geometry;
        if (index == 0) other.volume_id[0] ^= 1 else other.block_count += 1;
        var disk = SimStorage.init(allocator, index);
        defer disk.deinit();
        const volume = try Volume.init(allocator, disk.storage(), other);
        defer volume.close() catch @panic("close failed");
        var follower = try Repl.Follower.open(volume);
        const expected = if (index == 0) error.WrongVolume else error.GeometryMismatch;
        try testing.expectError(expected, Migration.begin(&primary, &follower, &authority, destination));
        try testing.expectEqual(0, local.snapshotCount());
    }

    var target = SimStorage.init(allocator, 103);
    defer target.deinit();
    const remote = try Volume.init(allocator, target.storage(), geometry);
    defer remote.close() catch @panic("close failed");
    var follower = try Repl.Follower.open(remote);
    var network: SimNetwork = .{ .follower = &follower };
    primary.link = network.link();

    var migration = try Migration.begin(&primary, &follower, &authority, destination);
    try migration.finishBaseline();
    try migration.prepareCutover();
    try migration.abort();
    _ = try primary.fuaWrite(first, &b);

    migration = try Migration.begin(&primary, &follower, &authority, destination);
    try migration.finishBaseline();
    try migration.prepareCutover();
    const renewed = try authority.takeover(id, original, original);
    try testing.expectError(error.Fenced, migration.commitCutover(allocator, .local, null));
    try testing.expectEqual(renewed, authority.current(id).?);
    try testing.expectEqual(lease.epoch, remote.writeEpoch());
    try checkFenced(&primary);
}

test "Primary.init rejects a volume with replica.mf still present" {
    var control = SimStorage.init(allocator, 201);
    defer control.deinit();
    var source = SimStorage.init(allocator, 202);
    defer source.deinit();
    var target = SimStorage.init(allocator, 203);
    defer target.deinit();

    var authority = try Authority.init(allocator, control.storage());
    defer authority.close() catch @panic("close failed");
    const lease = try authority.acquire(id, original);

    const local = try Volume.init(allocator, source.storage(), geometry);
    defer local.close() catch @panic("close failed");
    const remote = try Volume.init(allocator, target.storage(), geometry);
    defer remote.close() catch @panic("close failed");

    var follower = try Repl.Follower.open(remote);
    var network: SimNetwork = .{ .follower = &follower };
    var primary = try Repl.Primary.init(allocator, local, .{
        .owner = original,
        .epoch = lease.epoch,
        .authority = &authority,
        .mode = .local_plus_one,
        .link = network.link(),
    });
    defer primary.deinit();
    _ = try primary.fuaWrite(first, &a);

    try testing.expectError(error.ResyncRequired, Repl.Primary.init(allocator, remote, .{
        .owner = original,
        .epoch = lease.epoch,
        .authority = &authority,
        .mode = .local,
    }));
}
