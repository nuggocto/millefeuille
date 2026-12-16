const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const types = @import("types.zig");
const Volume = @import("volume.zig");
const Reference = @import("reference.zig");
const Storage = @import("storage.zig");
const Lab = @import("lab.zig");
const Record = @import("record.zig");
const Segment = @import("segment.zig");
const Checkpoint = @import("checkpoint.zig");
const Capacity = @import("capacity.zig");
const SimStorage = @import("storage_sim.zig");
const PosixStorage = @import("storage_posix.zig");

const geometry: Lab.Geometry = .{
    .volume_id = @splat(73),
    .block_count = 8,
    .segment_max_bytes = 3 * Record.write_size + Record.seal_size,
};
const first: types.SegmentId = .{ .value = 1 };
const seven: types.BlockId = .{ .value = 7 };
const other: types.BlockId = .{ .value = 2 };
const a: types.Block = @splat('A');
const b: types.Block = @splat('B');

fn runBoth(comptime exercise: anytype) !void {
    var sim = SimStorage.init(allocator, 37);
    defer sim.deinit();
    try exercise(sim.storage());

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    try exercise(posix.storage());
}

fn restart(volume: *Volume) !*Volume {
    const storage = volume.lab.storage;
    try volume.close();
    if (storage.backend == .sim) storage.backend.sim.crash();
    return Volume.open(allocator, storage);
}

fn expectViews(volume: *const Volume, model: *const Reference, snapshot: types.SnapshotId) !void {
    try testing.expectEqual(model.snapshotCount(), volume.snapshotCount());
    try testing.expectEqual(model.logicalDigest(), try volume.logicalDigest());
    try testing.expectEqual(try model.snapshotLogicalDigest(snapshot), try volume.snapshotLogicalDigest(snapshot));
    for (0..geometry.block_count) |index| {
        var block: types.Block = undefined;
        try volume.read(.{ .value = index }, &block);
        try testing.expectEqualSlices(u8, &try model.read(index), &block);
        try volume.readSnapshot(snapshot, .{ .value = index }, &block);
        try testing.expectEqualSlices(u8, &try model.readSnapshot(snapshot, index), &block);
    }
}

fn expectStale(volume: *Volume) !void {
    const before = volume.frontiers();
    const id = volume.active.id;
    const size = try volume.lab.storage.fileSize(volume.active.file);

    try testing.expectEqual(.skipped_stale, try volume.stepCompaction());
    try testing.expectEqual(before, volume.frontiers());
    try testing.expectEqual(id, volume.active.id);
    try testing.expectEqual(size, try volume.lab.storage.fileSize(volume.active.file));
}

fn exerciseRace(storage: Storage) !void {
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();
    const volume = try Volume.init(allocator, storage, geometry);
    _ = try volume.write(seven, &a);
    _ = try model.write(seven.value, &a);
    _ = try volume.write(other, &a);
    _ = try model.write(other.value, &a);
    const snapshot = try volume.createSnapshot();
    try testing.expectEqual(try model.createSnapshot(), snapshot);

    try testing.expect(!try volume.beginCompaction(null));
    try testing.expectError(error.InvalidSource, volume.beginCompaction(volume.active.id));
    try testing.expect(try volume.beginCompaction(first));
    try testing.expectError(error.CompactionInProgress, volume.beginCompaction(first));

    try testing.expectEqual(.copied, try volume.stepCompaction());
    _ = try volume.write(seven, &b);
    _ = try model.write(seven.value, &b);
    try expectStale(volume);

    try testing.expectEqual(.copied, try volume.stepCompaction());
    _ = try volume.discard(other);
    _ = try model.discard(other.value);
    try expectStale(volume);
    try testing.expectEqual(.finished, try volume.stepCompaction());
    try testing.expectEqual(model.flush(), volume.frontiers().durable.value);
    try expectViews(volume, &model, snapshot);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("close failed");
    try expectViews(recovered, &model, snapshot);
    var full = try recovered.replayFullLog(allocator);
    defer full.deinit();
    try testing.expectEqual(recovered.map.digest(), full.digest());
}

test "overwrite and discard after staging both skip relocation without appending" {
    try runBoth(exerciseRace);
}

fn contains(plan: *const Volume.GcPlan, id: u64) bool {
    for (plan.reclaimable_segments) |segment| {
        if (segment.value == id) return true;
    }
    return false;
}

fn exercisePins(storage: Storage) !void {
    const volume = try Volume.init(allocator, storage, geometry);
    _ = try volume.write(seven, &a);
    const snapshot = try volume.createSnapshot();
    try testing.expect(try volume.beginCompaction(first));
    try testing.expectEqual(.copied, try volume.stepCompaction());
    try testing.expectEqual(.relocated, try volume.stepCompaction());
    try testing.expectEqual(2, (try volume.map.get(seven)).?.segment_id.value);
    try testing.expectEqual(1, volume.map.memoryStats().unique_pages);
    try volume.finishCompaction();

    var block: types.Block = undefined;
    try volume.readSnapshot(snapshot, seven, &block);
    try testing.expectEqualSlices(u8, &a, &block);
    var pinned = try volume.planGc(allocator);
    defer pinned.deinit();
    try testing.expectEqual(0, pinned.reclaimable_segments.len);
    try testing.expectEqual(1, pinned.reclaimable_checkpoints.len);
    _ = try volume.collectGarbage(allocator);
    const source = Segment.fileName(first);
    const bytes = (try storage.statPath(&source)).size;

    const pin = try volume.acquireReadPin();
    const second = try volume.acquireReadPin();
    try volume.deleteSnapshot(snapshot);
    volume.releaseReadPin(pin);
    var held = try volume.planGc(allocator);
    defer held.deinit();
    try testing.expect(!contains(&held, 1));
    try testing.expect(!contains(&held, 3));
    _ = try volume.collectGarbage(allocator);
    try testing.expectEqual(bytes, (try storage.statPath(&source)).size);

    volume.releaseReadPin(second);
    const before = try volume.capacityStatus();
    var free = try volume.planGc(allocator);
    defer free.deinit();
    try testing.expectEqual(2, free.reclaimable_segments.len);
    try testing.expect(contains(&free, 1) and contains(&free, 3));
    try testing.expectEqual(bytes + Record.seal_size, free.reclaimable_bytes);
    try testing.expectEqual(before, try volume.capacityStatus());

    const stats = try volume.collectGarbage(allocator);
    try testing.expectEqual(2, stats.segments);
    try testing.expectEqual(0, stats.checkpoints);
    try testing.expectEqual(free.reclaimable_bytes, stats.reclaimed_bytes);
    try testing.expectEqual(before.used_bytes - stats.reclaimed_bytes, (try volume.capacityStatus()).used_bytes);
    try testing.expectError(error.FileNotFound, storage.statPath(&source));
    try testing.expectError(error.HistoryCompacted, volume.replayFullLog(allocator));

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("close failed");
    try recovered.read(seven, &block);
    try testing.expectEqualSlices(u8, &a, &block);
    try testing.expectEqual(0, recovered.snapshotCount());
    try testing.expectEqual(0, (try recovered.collectGarbage(allocator)).reclaimed_bytes);
    _ = try recovered.acquireReadPin();
}

test "snapshots and overlapping read pins retain roots and the original replay interval" {
    try runBoth(exercisePins);
}

fn exercisePending(storage: Storage) !void {
    const volume = try Volume.init(allocator, storage, geometry);
    _ = try volume.write(seven, &a);
    _ = try volume.checkpoint();
    _ = try volume.write(seven, &b);
    try testing.expectEqual(0, (try volume.collectGarbage(allocator)).segments);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("close failed");
    var block: types.Block = undefined;
    try recovered.read(seven, &block);
    try testing.expectEqualSlices(u8, &a, &block);
    try testing.expect(try recovered.beginCompaction(first));
    try testing.expectEqual(.copied, try recovered.stepCompaction());
    _ = try recovered.discard(seven);
    _ = try recovered.checkpoint();
    var staged = try recovered.planGc(allocator);
    defer staged.deinit();
    try testing.expect(!contains(&staged, 1));
    try testing.expect(contains(&staged, 2));
    try testing.expectEqual(1, (try recovered.collectGarbage(allocator)).segments);
    _ = try storage.statPath(&Segment.fileName(first));
    try expectStale(recovered);
    recovered.abortCompaction();
    try testing.expectError(error.NoCompaction, recovered.stepCompaction());
    try testing.expectEqual(1, (try recovered.collectGarbage(allocator)).segments);
}

test "GC protects an unflushed overwrite's durable predecessor and a staged source" {
    try runBoth(exercisePending);
}

fn exerciseSelection(storage: Storage) !void {
    const volume = try Volume.init(allocator, storage, geometry);
    defer volume.close() catch @panic("close failed");
    _ = try volume.write(seven, &a);
    _ = try volume.write(seven, &b);
    _ = try volume.checkpoint();
    _ = try volume.write(other, &a);
    _ = try volume.write(other, &b);
    _ = try volume.write(other, &a);
    _ = try volume.checkpoint();

    try testing.expect(try volume.beginCompaction(null));
    try testing.expectEqual(2, volume.compaction.?.source.value);
    try volume.finishCompaction();
    try testing.expect(try volume.beginCompaction(null));
    try testing.expectEqual(1, volume.compaction.?.source.value);
    try volume.finishCompaction();
    try testing.expect(!try volume.beginCompaction(null));

    var plan = try volume.planGc(allocator);
    defer plan.deinit();
    try testing.expectEqual(2, plan.reclaimable_segments.len);
    try testing.expectEqual(3, plan.reclaimable_checkpoints.len);
    var bytes: u64 = 5 * Record.write_size + 2 * Record.seal_size;
    for (plan.reclaimable_checkpoints, 1..) |id, index| {
        try testing.expectEqual(index, id.value);
        bytes += (try storage.statPath(&Checkpoint.fileName(id))).size;
    }
    try testing.expectEqual(bytes, plan.reclaimable_bytes);
    try testing.expectEqual(bytes, (try volume.collectGarbage(allocator)).reclaimed_bytes);
}

test "automatic compaction picks the most dead bytes and GC accounts each superseded file" {
    try runBoth(exerciseSelection);
}

fn compactAndCollect(volume: *Volume) !void {
    try testing.expect(try volume.beginCompaction(.{ .value = 2 }));
    try testing.expectEqual(.copied, try volume.stepCompaction());
    _ = try volume.fuaWrite(other, &b);
    try testing.expectEqual(.skipped_stale, try volume.stepCompaction());
    try testing.expectEqual(.copied, try volume.stepCompaction());
    try testing.expectEqual(.relocated, try volume.stepCompaction());
    try testing.expectEqual(.finished, try volume.stepCompaction());

    const stats = try volume.collectGarbage(allocator);
    try testing.expectEqual(1, stats.segments);
    try testing.expectEqual(2, stats.checkpoints);
}

const Fault = enum { crash, tear, sync };

fn faultTrial(fault: Fault, step: u64) !struct { steps: u64, interrupted: bool } {
    var sim = SimStorage.init(allocator, step);
    defer sim.deinit();
    const storage = sim.storage();
    const volume = try Volume.init(allocator, storage, geometry);
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();

    _ = try volume.write(seven, &b);
    _ = try model.write(seven.value, &b);
    const snapshot = try volume.createSnapshot();
    try testing.expectEqual(try model.createSnapshot(), snapshot);
    _ = try volume.write(other, &a);
    _ = try model.write(other.value, &a);
    _ = try volume.write(seven, &a);
    _ = try model.write(seven.value, &a);
    _ = try volume.checkpoint();
    _ = model.flush();

    sim.reorder_on_crash = true;
    const start = sim.step;
    switch (fault) {
        .crash => sim.crash_at = start + step,
        .tear => sim.tear_at = start + step,
        .sync => sim.fail_sync_at = start + step,
    }

    var interrupted = false;
    if (compactAndCollect(volume)) {
        sim.crash_at = null;
        sim.tear_at = null;
        sim.fail_sync_at = null;
    } else |err| {
        interrupted = true;
        if (fault == .sync) {
            try testing.expectEqual(error.RecoveryRequired, err);
            try testing.expectError(error.RecoveryRequired, volume.write(seven, &b));
            try testing.expectError(error.RecoveryRequired, volume.collectGarbage(allocator));
            try testing.expectError(error.RecoveryRequired, volume.stepCompaction());
        } else {
            try testing.expectEqual(error.PowerLoss, err);
        }
    }

    const steps = sim.step - start;
    const acknowledged = volume.frontiers().durable.value;
    if (!interrupted or fault == .sync) sim.crash();
    volume.close() catch |err| if (err != error.InvalidHandle) return err;

    const recovered = try Volume.open(allocator, storage);
    defer recovered.close() catch @panic("close failed");
    const durable = recovered.frontiers().durable.value;
    try testing.expect(durable >= acknowledged and durable >= 3 and durable <= 5);
    if (durable >= 4) _ = try model.fuaWrite(other.value, &b);
    if (durable == 5) _ = try model.fuaWrite(seven.value, &a);
    try expectViews(recovered, &model, snapshot);
    try testing.expectEqual(model.durable_seq, durable);

    const source = Segment.fileName(.{ .value = 2 });
    if (storage.statPath(&source)) |_| {
        var replay = try recovered.replayFullLog(allocator);
        defer replay.deinit();
        try testing.expectEqual(recovered.map.digest(), replay.digest());
    } else |err| {
        try testing.expectEqual(error.FileNotFound, err);
        try testing.expectEqual(5, durable);
        try testing.expectEqual(3, recovered.manifest.record.checkpoint_id.value);
        try testing.expectError(error.HistoryCompacted, recovered.replayFullLog(allocator));
    }

    _ = try recovered.collectGarbage(allocator);
    _ = try recovered.fuaWrite(seven, &a);
    try expectViews(recovered, &model, snapshot);
    return .{ .steps = steps, .interrupted = interrupted };
}

test "power loss at each compaction and GC step preserves acknowledged writes and snapshots" {
    const baseline = try faultTrial(.crash, std.math.maxInt(u32));
    try testing.expect(!baseline.interrupted);
    for ([_]Fault{ .crash, .tear, .sync }) |fault| {
        var interrupted: usize = 0;
        for (1..baseline.steps + 1) |step| {
            errdefer std.debug.print("compaction {s} at step {d}\n", .{ @tagName(fault), step });
            const result = try faultTrial(fault, step);
            if (result.interrupted) interrupted += 1;
        }
        if (fault == .crash) try testing.expectEqual(baseline.steps, interrupted);
        try testing.expect(interrupted > 0);
    }
}

fn expectRefusal(volume: *Volume) !void {
    const frontiers = volume.frontiers();
    const before = try volume.capacityStatus();
    const root = volume.map.digest();
    const manifest = volume.manifest.record;

    try testing.expectError(error.NoSpaceLeft, volume.write(seven, &a));
    try testing.expectError(error.NoSpaceLeft, volume.discard(other));
    try testing.expectError(error.NoSpaceLeft, volume.fuaWrite(other, &a));
    try testing.expectError(error.NoSpaceLeft, volume.createSnapshot());

    try testing.expectEqual(frontiers, volume.frontiers());
    try testing.expectEqual(root, volume.map.digest());
    try testing.expectEqual(manifest, volume.manifest.record);
    try testing.expectEqual(before, try volume.capacityStatus());
}

fn exerciseCapacity(storage: Storage) !void {
    const Manifest = @import("manifest.zig");
    const writes = 72;
    const temp = "staging";
    const base = Lab.marker_size + Manifest.slot_size * Manifest.slot_count;
    const metadata = base + Checkpoint.snapshotBytes(2) + Checkpoint.checkpointBytes(2, 1);
    const segments = (2 + writes) * Record.write_size + (writes / 3) * Record.seal_size;
    const target = metadata + segments + temp.len;
    var bounded = geometry;
    bounded.capacity_bytes = (target * 10 + 8) / 9;

    const volume = try Volume.init(allocator, storage, bounded);
    const file = try storage.createFile("pending.tmp");
    try storage.writeAll(file, temp, 0);
    try storage.fsyncFile(file);
    try storage.closeFile(file);
    try storage.fsyncDir();

    _ = try volume.write(seven, &a);
    _ = try volume.write(other, &a);
    const snapshot = try volume.createSnapshot();
    const initial = try volume.capacityStatus();
    try testing.expectEqual(.normal, initial.pressure);
    try testing.expectEqual(metadata, initial.metadata_bytes);
    try testing.expectEqual(temp.len, initial.temp_bytes);
    try testing.expectEqual(bounded.capacity_bytes * 8 / 10, initial.low_space_bytes);
    try testing.expectEqual(target, initial.hard_refusal_bytes);

    var low = false;
    for (0..writes) |index| {
        _ = try volume.write(if (index == 0) other else seven, &b);
        const status = try volume.capacityStatus();
        if (status.pressure == .low_space) {
            try testing.expect(status.used_bytes >= status.low_space_bytes);
            low = true;
        }
    }
    try testing.expect(low);
    const full = try volume.capacityStatus();
    try testing.expectEqual(.hard_refusal, full.pressure);
    try testing.expectEqual(segments, full.segment_bytes);
    try testing.expectEqual(target, full.used_bytes);
    try expectRefusal(volume);
    _ = try volume.flush();

    const recovered = try restart(volume);
    try testing.expectEqual(full, try recovered.capacityStatus());
    try expectRefusal(recovered);
    _ = try recovered.checkpoint();
    var pinned = try recovered.planGc(allocator);
    defer pinned.deinit();
    try testing.expect(!contains(&pinned, 1));
    try testing.expect(pinned.reclaimable_segments.len > 0);
    try testing.expect((try recovered.capacityStatus()).used_bytes > full.hard_refusal_bytes);
    try expectRefusal(recovered);
    var block: types.Block = undefined;
    try recovered.readSnapshot(snapshot, seven, &block);
    try testing.expectEqualSlices(u8, &a, &block);

    try recovered.deleteSnapshot(snapshot);
    try testing.expect(try recovered.beginCompaction(null));
    try testing.expectEqual(2, recovered.compaction.?.source.value);
    try recovered.finishCompaction();
    const peak = try recovered.capacityStatus();
    try testing.expect(peak.used_bytes > peak.hard_refusal_bytes and peak.used_bytes <= peak.capacity_bytes);

    var free = try recovered.planGc(allocator);
    defer free.deinit();
    try testing.expect(contains(&free, 1) and contains(&free, 2));
    const stats = try recovered.collectGarbage(allocator);
    const after = try recovered.capacityStatus();
    try testing.expectEqual(peak.used_bytes - stats.reclaimed_bytes, after.used_bytes);
    try testing.expectEqual(.normal, after.pressure);
    try testing.expectEqual(temp.len, after.temp_bytes);
    _ = try recovered.fuaWrite(seven, &a);

    const again = try restart(recovered);
    defer again.close() catch @panic("close failed");
    try again.read(seven, &block);
    try testing.expectEqualSlices(u8, &a, &block);
    try again.read(other, &block);
    try testing.expectEqualSlices(u8, &b, &block);
    try testing.expectEqual(0, again.snapshotCount());
}

test "snapshot-pinned bytes count through low space, hard refusal and reserve-funded recovery" {
    try runBoth(exerciseCapacity);
}

fn exerciseReserve(storage: Storage) !void {
    var bounded = geometry;
    bounded.capacity_bytes = Capacity.minRequiredCapacity(bounded) - 1;
    try testing.expectError(error.InvalidGeometry, Volume.init(allocator, storage, bounded));
    bounded.capacity_bytes += 1;
    const volume = try Volume.init(allocator, storage, bounded);
    defer volume.close() catch @panic("close failed");
    const status = try volume.capacityStatus();
    const reserve = 2 * (geometry.segment_max_bytes + Capacity.maxCheckpointBytes(geometry));
    try testing.expectEqual(reserve, status.reserve_bytes);
    try testing.expectEqual(status.capacity_bytes - status.reserve_bytes, status.hard_refusal_bytes);
    try testing.expectEqual(status.hard_refusal_bytes, status.low_space_bytes);
    _ = try volume.fuaWrite(seven, &a);
    try expectRefusal(volume);

    while (true) {
        const before = try volume.capacityStatus();
        if (volume.checkpoint()) |_| {
            try testing.expect((try volume.capacityStatus()).used_bytes <= bounded.capacity_bytes);
        } else |err| {
            try testing.expectEqual(error.NoSpaceLeft, err);
            try testing.expectEqual(before, try volume.capacityStatus());
            break;
        }
    }
    try testing.expect((try volume.collectGarbage(allocator)).reclaimed_bytes > 0);
    _ = try volume.checkpoint();
}

test "the reserve caps both watermarks and maintenance stops at the actual capacity" {
    try runBoth(exerciseReserve);
}

fn exerciseMissingSource(storage: Storage) !void {
    const volume = try Volume.init(allocator, storage, geometry);
    defer volume.close() catch @panic("close failed");
    _ = try volume.write(seven, &a);
    _ = try volume.checkpoint();

    const source = Segment.fileName(first);
    const file = try storage.openFile(&source);
    try storage.ftruncate(file, Record.write_size);
    try storage.closeFile(file);
    try testing.expectError(error.Corrupt, volume.beginCompaction(first));
    try testing.expectError(error.NoCompaction, volume.stepCompaction());

    try volume.lab.unlink(&source);
    try testing.expectError(error.Corrupt, volume.replayFullLog(allocator));
    try testing.expectError(error.Corrupt, volume.beginCompaction(first));
}

test "unsealed sources cannot be compacted and missing live segments are corruption" {
    try runBoth(exerciseMissingSource);
}

fn allocateMaintenance(memory: std.mem.Allocator, storage: Storage) !void {
    const volume = try Volume.open(memory, storage);
    defer volume.close() catch @panic("close failed");

    _ = try volume.acquireReadPin();
    try testing.expect(try volume.beginCompaction(null));
    try testing.expectEqual(.copied, try volume.stepCompaction());
    var plan = try volume.planGc(memory);
    defer plan.deinit();
    try testing.expectEqual(1, plan.reclaimable_segments.len);
    try testing.expectEqual(1, plan.reclaimable_checkpoints.len);
    _ = try volume.capacityStatus();
}

test "pins, staged candidates and GC lists unwind on allocation failure and close" {
    var sim = SimStorage.init(allocator, 52);
    defer sim.deinit();
    const storage = sim.storage();
    const volume = try Volume.init(allocator, storage, geometry);
    _ = try volume.write(seven, &a);
    _ = try volume.checkpoint();
    _ = try volume.write(seven, &a);
    _ = try volume.write(seven, &b);
    _ = try volume.checkpoint();
    try volume.close();

    try testing.checkAllAllocationFailures(allocator, allocateMaintenance, .{storage});
}

test "admission projects rotation and snapshot costs before accepting a sequence or flushing" {
    const snapshot_growth = Record.seal_size + Checkpoint.snapshotBytes(1) + Checkpoint.checkpointBytes(1, 1);
    for ([_]u64{ snapshot_growth, Record.seal_size + Record.write_size, Record.seal_size + Record.discard_size }) |growth| {
        var sim = SimStorage.init(allocator, 9);
        defer sim.deinit();
        var bounded = geometry;
        bounded.segment_max_bytes = Record.write_size + Record.seal_size;
        bounded.capacity_bytes = Capacity.minRequiredCapacity(bounded) + growth - 1;
        const volume = try Volume.init(allocator, sim.storage(), bounded);
        defer volume.close() catch @panic("close failed");
        _ = try volume.write(seven, &a);
        const before = try volume.capacityStatus();
        const frontier = volume.frontiers();
        try testing.expectEqual(growth - 1, before.hard_refusal_bytes - before.used_bytes);

        if (growth == snapshot_growth) {
            try testing.expectError(error.NoSpaceLeft, volume.createSnapshot());
        } else if (growth == Record.seal_size + Record.write_size) {
            try testing.expectError(error.NoSpaceLeft, volume.write(other, &b));
        } else {
            try testing.expectError(error.NoSpaceLeft, volume.discard(seven));
        }

        try testing.expectEqual(before, try volume.capacityStatus());
        try testing.expectEqual(frontier, volume.frontiers());
        try testing.expectEqual(1, (try volume.flush()).value);
    }
}

test "bounded admission tracks rotation, snapshot removal and GC between directory scans" {
    var sim = SimStorage.init(allocator, 128);
    defer sim.deinit();
    var bounded = geometry;
    bounded.capacity_bytes = 128 * 1024;
    const volume = try Volume.init(allocator, sim.storage(), bounded);
    defer volume.close() catch @panic("close failed");

    _ = try volume.write(seven, &a);
    const snapshot = try volume.createSnapshot();
    for (0..7) |_| _ = try volume.write(seven, &b);
    _ = try volume.discard(seven);
    try volume.deleteSnapshot(snapshot);
    _ = try volume.collectGarbage(allocator);

    while (volume.write(other, &b)) |_| {} else |err| try testing.expectEqual(error.NoSpaceLeft, err);
    const full = try Capacity.status(allocator, &volume.lab);
    try testing.expect(full.used_bytes <= full.hard_refusal_bytes);
    try testing.expect(full.hard_refusal_bytes - full.used_bytes < Record.write_size + Record.seal_size);
}
