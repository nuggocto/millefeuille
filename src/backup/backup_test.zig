const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const types = @import("../engine/types.zig");
const Lab = @import("../engine/lab.zig");
const Storage = @import("../engine/storage.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const SimStorage = @import("../engine/storage_sim.zig");
const Segment = @import("../engine/segment.zig");
const Volume = @import("../engine/volume.zig");
const Reference = @import("../engine/reference.zig");
const ObjectStore = @import("object_store.zig");
const Local = ObjectStore.LocalObjectStore;
const Backup = @import("backup.zig");
const Format = @import("backup_format.zig");

const id: Backup.BackupId = .{ .value = 19 };
const geometry: Lab.Geometry = .{
    .volume_id = @splat(21),
    .block_count = 8,
    .segment_max_bytes = 65536,
    .capacity_bytes = 1024 * 1024,
};
const epoch: types.WriteEpoch = .{ .value = 7 };
const stale: types.WriteEpoch = .{ .value = 6 };
const first: types.BlockId = .{ .value = 0 };
const last: types.BlockId = .{ .value = 7 };
const a: types.Block = @splat('A');
const b: types.Block = @splat('B');
const c: types.Block = @splat('C');
const zero: types.Block = @splat(0);

fn write(volume: *Volume, model: *Reference, block: u64, data: *const types.Block) !void {
    _ = try volume.writeWithEpoch(epoch, .{ .value = block }, data);
    _ = try model.write(block, data);
}

fn discard(volume: *Volume, model: *Reference, block: u64) !void {
    _ = try volume.discardWithEpoch(epoch, .{ .value = block });
    _ = try model.discard(block);
}

fn snapshot(volume: *Volume, model: *Reference, keep: bool) !void {
    const snap = try volume.createSnapshotWithEpoch(epoch);
    try testing.expectEqual(try model.createSnapshot(), snap);
    if (!keep) {
        try volume.deleteSnapshotWithEpoch(epoch, snap);
        try model.deleteSnapshot(snap);
    }
}

fn verify(volume: *Volume, model: *const Reference) !void {
    try testing.expectEqual(geometry, volume.lab.geometry);
    try testing.expectEqual(epoch, volume.writeEpoch());
    try testing.expectError(error.StaleEpoch, volume.writeWithEpoch(stale, first, &a));
    try testing.expectEqual(model.logicalDigest(), try volume.logicalDigest());
    try testing.expectEqual(model.snapshotCount(), volume.snapshotCount());
    try testing.expectEqual(model.last_snapshot_id, volume.last_snapshot_id);

    var ids: [types.max_snapshots]types.SnapshotId = undefined;
    const retained = try volume.snapshotIds(&ids);
    try testing.expectEqual(2, retained[0].value);
    try testing.expectEqual(4, retained[1].value);
    for (retained) |snap| {
        try testing.expectEqual(try model.snapshotLogicalDigest(snap), try volume.snapshotLogicalDigest(snap));
    }
    for (0..geometry.block_count) |index| {
        var block: types.Block = undefined;
        try volume.read(.{ .value = index }, &block);
        try testing.expectEqualSlices(u8, &try model.read(index), &block);
        for (retained) |snap| {
            try volume.readSnapshot(snap, .{ .value = index }, &block);
            try testing.expectEqualSlices(u8, &try model.readSnapshot(snap, index), &block);
        }
    }

    var replay = try volume.replayFullLog(allocator);
    defer replay.deinit();
    try testing.expectEqual(volume.map.digest(), replay.digest());
}

fn online(source: Storage, objects: Storage, target: Storage) !void {
    const volume = try Volume.init(allocator, source, geometry);
    defer volume.close() catch @panic("close failed");
    var local = try Local.init(allocator, objects);
    defer local.close() catch @panic("close failed");
    const store = local.store();
    var model = try Reference.init(allocator, geometry.block_count);
    defer model.deinit();
    try volume.adoptEpoch(epoch);

    try snapshot(volume, &model, false);
    try write(volume, &model, 0, &a);
    try write(volume, &model, 1, &a);
    const retained_segment = volume.active.id;
    try snapshot(volume, &model, true);
    try write(volume, &model, 0, &b);
    try discard(volume, &model, 1);
    try snapshot(volume, &model, false);
    try write(volume, &model, 7, &a);
    try snapshot(volume, &model, true);
    try snapshot(volume, &model, false);
    try discard(volume, &model, 0);
    try write(volume, &model, 2, &b);
    try write(volume, &model, 3, &zero);
    _ = model.flush();

    try testing.expectError(error.EpochRequired, Backup.begin(allocator, volume, store, id, null));
    try testing.expectError(error.StaleEpoch, Backup.begin(allocator, volume, store, id, stale));
    try testing.expectError(error.EpochNotAdopted, Backup.begin(allocator, volume, store, id, .{ .value = 8 }));
    const previous = volume.active.id;
    var job = try Backup.begin(allocator, volume, store, id, epoch);
    defer job.abort() catch @panic("abort failed");
    try testing.expectEqual(previous.value + 1, volume.active.id.value);
    try testing.expectEqual(6, job.baseline.value);
    try testing.expectEqual(3, volume.snapshotCount());
    _ = try job.step();

    try volume.deleteSnapshotWithEpoch(epoch, .{ .value = 2 });
    _ = try volume.writeWithEpoch(epoch, .{ .value = 2 }, &c);
    _ = try volume.discardWithEpoch(epoch, last);
    _ = try volume.flushWithEpoch(epoch);
    _ = try job.step();
    const added = try volume.createSnapshotWithEpoch(epoch);
    try testing.expect(try volume.beginCompactionWithEpoch(epoch, previous));
    try volume.finishCompactionWithEpoch(epoch);
    _ = try volume.collectGarbageWithEpoch(epoch, allocator);
    _ = try source.statPath(&Segment.fileName(retained_segment));
    const updated = try volume.logicalDigest();
    try testing.expect(!std.mem.eql(u8, &updated, &model.logicalDigest()));

    try job.run();
    try testing.expectEqual(updated, try volume.logicalDigest());
    try testing.expectEqual(updated, try volume.snapshotLogicalDigest(added));
    try testing.expectEqual(2, volume.snapshotCount());
    try testing.expectError(error.SnapshotNotFound, volume.snapshotLogicalDigest(job.baseline));
    try testing.expectError(error.ObjectAlreadyExists, Backup.begin(allocator, volume, store, id, epoch));
    _ = try volume.collectGarbageWithEpoch(epoch, allocator);
    try testing.expectError(error.FileNotFound, source.statPath(&Segment.fileName(retained_segment)));

    const manifest = try Backup.readManifest(allocator, store, id);
    try testing.expectEqual(model.durable_seq, manifest.durable_seq.value);
    try testing.expectEqual(5, manifest.last_snapshot_id.value);
    try testing.expectEqual(model.logicalDigest(), manifest.live.logical_digest);
    const names = try objects.listDir(allocator);
    defer allocator.free(names);
    var blocks: usize = 0;
    for (names) |*name| {
        if (std.mem.startsWith(u8, name.slice(), "obj-")) blocks += 1;
    }
    try testing.expectEqual(2, blocks);
    try testing.expect(!try store.exists(&Format.objectKey("obj", Format.hash(&zero))));

    const restored = try Backup.restore(allocator, target, store, id);
    try verify(restored, &model);
    try restored.close();
    try testing.expectError(error.DirectoryNotEmpty, Backup.restore(allocator, target, store, id));

    const reopened = try Volume.open(allocator, target);
    defer reopened.close() catch @panic("close failed");
    try verify(reopened, &model);
    try testing.expectEqual(6, (try reopened.createSnapshotWithEpoch(epoch)).value);
    const location = (try reopened.map.get(last)).?;
    try testing.expect(try reopened.beginCompactionWithEpoch(epoch, location.segment_id));
    try reopened.finishCompactionWithEpoch(epoch);
    _ = try reopened.collectGarbageWithEpoch(epoch, allocator);
    try testing.expectEqual(model.logicalDigest(), try reopened.logicalDigest());
}

test "online backup pins deleted snapshots during GC and restores exact IDs and epoch on simulated storage" {
    var source = SimStorage.init(allocator, 1);
    defer source.deinit();
    var objects = SimStorage.init(allocator, 2);
    defer objects.deinit();
    var target = SimStorage.init(allocator, 3);
    defer target.deinit();
    try online(source.storage(), objects.storage(), target.storage());
}

test "online backup restores live and retained images on Linux files" {
    var source_dir = testing.tmpDir(.{ .iterate = true });
    defer source_dir.cleanup();
    var objects_dir = testing.tmpDir(.{ .iterate = true });
    defer objects_dir.cleanup();
    var target_dir = testing.tmpDir(.{ .iterate = true });
    defer target_dir.cleanup();
    var source: PosixStorage = .{ .dir = source_dir.dir };
    var objects: PosixStorage = .{ .dir = objects_dir.dir };
    var target: PosixStorage = .{ .dir = target_dir.dir };
    try online(source.storage(), objects.storage(), target.storage());
}

fn expectRejected(store: ObjectStore, expected: anyerror) !void {
    var target = SimStorage.init(allocator, 41);
    defer target.deinit();
    try testing.expectError(expected, Backup.restore(allocator, target.storage(), store, id));
    if (Volume.open(allocator, target.storage())) |unexpected| {
        try unexpected.close();
        return error.PartialRestore;
    } else |err| {
        try testing.expect(err == error.Corrupt or err == error.InvalidVolume);
    }
}

fn interruptPublication(step: u64, tear: bool) !bool {
    var source = SimStorage.init(allocator, 21);
    defer source.deinit();
    var objects = SimStorage.init(allocator, step);
    defer objects.deinit();
    objects.reorder_on_crash = true;
    const volume = try Volume.init(allocator, source.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    var local = try Local.init(allocator, objects.storage());
    defer local.close() catch @panic("close failed");

    _ = try volume.write(first, &a);
    _ = try volume.write(last, &b);
    const digest = try volume.logicalDigest();
    var job = try Backup.begin(allocator, volume, local.store(), id, null);
    defer job.abort() catch @panic("abort failed");
    try testing.expectEqual(2, volume.active.id.value);
    var scanner = try Segment.scan(&volume.lab, .{ .value = 1 }, null);
    defer scanner.close() catch @panic("close failed");
    while (try scanner.next() != null) {}
    try testing.expect(scanner.sealed);
    _ = try volume.fuaWrite(last, &c);

    while (true) {
        const progress = try job.step();
        try expectRejected(local.store(), error.BackupIncomplete);
        if (progress == .copied_map) break;
    }

    if (tear) {
        objects.tear_at = objects.step + step;
    } else {
        objects.crash_at = objects.step + step;
    }
    const result = job.step();
    objects.crash_at = null;
    objects.tear_at = null;
    const committed = if (result) |progress| success: {
        try testing.expectEqual(.committed, progress);
        break :success true;
    } else |err| failed: {
        try testing.expectEqual(error.PowerLoss, err);
        try job.abort();
        break :failed false;
    };
    try testing.expectEqual(0, volume.snapshotCount());

    objects.crash();
    try testing.expectError(error.InvalidHandle, local.close());
    local = try Local.open(objects.storage());
    try testing.expectError(error.FileNotFound, objects.storage().statPath("object.tmp"));
    if (!committed) {
        try expectRejected(local.store(), error.BackupIncomplete);
        return false;
    }

    var target = SimStorage.init(allocator, 57);
    defer target.deinit();
    const restored = try Backup.restore(allocator, target.storage(), local.store(), id);
    defer restored.close() catch @panic("close failed");
    try testing.expectEqual(digest, try restored.logicalDigest());
    try testing.expectEqual(0, restored.snapshotCount());
    try testing.expectEqual(0, restored.last_snapshot_id.value);
    return true;
}

test "backup seals a partial first segment and rejects every incomplete prefix and interrupted manifest put" {
    var step: u64 = 1;
    var torn = false;
    while (!try interruptPublication(step, false)) : (step += 1) {
        if (!try interruptPublication(step, true)) torn = true;
    }
    try testing.expect(torn);
}

fn sample(store: ObjectStore) ![32]u8 {
    var source = SimStorage.init(allocator, 31);
    defer source.deinit();
    const volume = try Volume.init(allocator, source.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    _ = try volume.write(first, &a);
    _ = try volume.createSnapshot();
    _ = try volume.discard(first);
    _ = try volume.write(last, &b);
    var job = try Backup.begin(allocator, volume, store, id, null);
    defer job.abort() catch @panic("abort failed");
    while (try job.step() != .committed) try expectRejected(store, error.BackupIncomplete);
    return volume.logicalDigest();
}

test "missing or corrupt objects and inconsistent logical images never publish a restore" {
    var disk = SimStorage.init(allocator, 70);
    defer disk.deinit();
    var local = try Local.init(allocator, disk.storage());
    defer local.close() catch @panic("close failed");
    const store = local.store();
    _ = try sample(store);

    const names = try disk.storage().listDir(allocator);
    defer allocator.free(names);
    for (names) |*name| {
        const key = name.slice();
        if (std.mem.eql(u8, key, "objects.mf")) continue;
        const data = try store.get(allocator, key);
        defer allocator.free(data);
        try store.delete(key);
        try expectRejected(store, error.BackupIncomplete);

        data[0] ^= 1;
        try store.put(key, data);
        try expectRejected(store, error.CorruptBackup);
        try store.delete(key);
        data[0] ^= 1;
        try store.put(key, data);
    }

    var manifest = try Backup.readManifest(allocator, store, id);
    const key = Format.manifestKey(id);
    var buffer: Backup.Manifest.Buffer = undefined;
    try store.delete(&key);
    manifest.live.logical_digest[0] ^= 1;
    try store.put(&key, manifest.encode(&buffer));
    try expectRejected(store, error.CorruptBackup);
    manifest.live.logical_digest[0] ^= 1;

    const map = try store.get(allocator, &Format.objectKey("map", manifest.live.map_digest));
    defer allocator.free(map);
    map[map.len - 1] ^= 1;
    manifest.live.map_digest = Format.hash(map);
    try store.put(&Format.objectKey("map", manifest.live.map_digest), map);
    try store.delete(&key);
    try store.put(&key, manifest.encode(&buffer));
    try expectRejected(store, error.CorruptBackup);

    const zero_digest = Format.hash(&zero);
    @memcpy(map[Format.entryOffset(0)..][0..32], &zero_digest);
    Format.checksum(map);
    manifest.live.map_digest = Format.hash(map);
    try store.put(&Format.objectKey("obj", zero_digest), &zero);
    try store.put(&Format.objectKey("map", manifest.live.map_digest), map);
    try store.delete(&key);
    try store.put(&key, manifest.encode(&buffer));
    try expectRejected(store, error.CorruptBackup);
}

test "backup abort releases a slot and a full snapshot catalog refuses backup without flushing" {
    var source = SimStorage.init(allocator, 6);
    defer source.deinit();
    var objects = SimStorage.init(allocator, 7);
    defer objects.deinit();
    var local = try Local.init(allocator, objects.storage());
    defer local.close() catch @panic("close failed");
    const volume = try Volume.init(allocator, source.storage(), geometry);
    defer volume.close() catch @panic("close failed");

    _ = try volume.write(first, &a);
    var job = try Backup.begin(allocator, volume, local.store(), id, null);
    _ = try job.step();
    try job.abort();
    try testing.expectEqual(0, volume.snapshotCount());
    try expectRejected(local.store(), error.BackupIncomplete);

    for (0..types.max_snapshots) |_| _ = try volume.createSnapshot();
    _ = try volume.write(last, &b);
    const before = volume.frontiers();
    const segment = volume.active.id;
    try testing.expectError(error.TooManySnapshots, Backup.begin(allocator, volume, local.store(), id, null));
    try testing.expectEqual(before, volume.frontiers());
    try testing.expectEqual(segment, volume.active.id);
    try testing.expectEqual(types.max_snapshots, volume.snapshotCount());
}

test "crashing at every restore I/O only exposes a complete volume" {
    var disk = SimStorage.init(allocator, 55);
    defer disk.deinit();
    var local = try Local.init(allocator, disk.storage());
    defer local.close() catch @panic("close failed");
    const digest = try sample(local.store());

    var step: u64 = 1;
    while (true) : (step += 1) {
        errdefer std.debug.print("restore step {d}\n", .{step});

        var target = SimStorage.init(allocator, step);
        defer target.deinit();
        target.reorder_on_crash = true;
        target.crash_at = step;

        const result = Backup.restore(allocator, target.storage(), local.store(), id);
        target.crash_at = null;

        if (result) |volume| {
            try volume.close();
            target.crash();

            const reopened = try Volume.open(allocator, target.storage());
            defer reopened.close() catch @panic("close failed");
            try testing.expectEqual(digest, try reopened.logicalDigest());
            try testing.expectEqual(1, reopened.snapshotCount());
            break;
        } else |err| {
            try testing.expectEqual(error.PowerLoss, err);
            try testing.expectError(error.FileNotFound, target.storage().statPath("manifest.mf"));
        }
    }
}

fn allocationRestore(failing: std.mem.Allocator, store: ObjectStore) !void {
    var target = SimStorage.init(allocator, 53);
    defer target.deinit();
    const volume = Backup.restore(failing, target.storage(), store, id) catch |err| {
        try testing.expectError(error.FileNotFound, target.storage().statPath("manifest.mf"));
        return err;
    };
    try volume.close();
}

fn allocationCapture(failing: std.mem.Allocator, store: ObjectStore) !void {
    var source = SimStorage.init(allocator, 54);
    defer source.deinit();
    const volume = try Volume.init(allocator, source.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    _ = try volume.write(first, &a);
    _ = try volume.createSnapshot();
    _ = try volume.write(first, &b);
    var job = try Backup.begin(failing, volume, store, .{ .value = 41 }, null);
    try job.abort();
}

test "allocation failures during capture and restore release map references and never publish partial data" {
    var disk = SimStorage.init(allocator, 52);
    defer disk.deinit();
    var local = try Local.init(allocator, disk.storage());
    defer local.close() catch @panic("close failed");
    _ = try sample(local.store());
    try testing.checkAllAllocationFailures(allocator, allocationCapture, .{local.store()});
    try testing.checkAllAllocationFailures(allocator, allocationRestore, .{local.store()});
}

test "backup manifest rejects inconsistent IDs, geometry, version and lengths even with valid checksums" {
    var disk = SimStorage.init(allocator, 49);
    defer disk.deinit();
    var local = try Local.init(allocator, disk.storage());
    defer local.close() catch @panic("close failed");
    _ = try sample(local.store());
    var manifest = try Backup.readManifest(allocator, local.store(), id);
    var buffer: Backup.Manifest.Buffer = undefined;
    const valid = manifest.encode(&buffer);
    try testing.expectError(error.CorruptBackup, Backup.Manifest.decode(valid, .{ .value = 13 }));
    for (0..valid.len) |end| try testing.expectError(error.CorruptBackup, Backup.Manifest.decode(valid[0..end], id));

    for ([_]usize{ 0, 8, 36, 76, 148, 152 }) |offset| {
        const size = manifest.encode(&buffer).len;
        buffer[offset] = 0;
        Format.checksum(buffer[0..size]);
        try testing.expectError(error.CorruptBackup, Backup.Manifest.decode(buffer[0..size], id));
    }

    manifest.snapshots[1] = manifest.snapshots[0];
    manifest.snapshot_count = 2;
    try testing.expectError(error.CorruptBackup, Backup.Manifest.decode(manifest.encode(&buffer), id));
}

test "overlapping backups cannot capture a temporary baseline and verification catches corrupt reuse" {
    var source = SimStorage.init(allocator, 71);
    defer source.deinit();
    const volume = try Volume.init(allocator, source.storage(), geometry);
    defer volume.close() catch @panic("close failed");
    var objects = SimStorage.init(allocator, 72);
    defer objects.deinit();
    var local = try Local.init(allocator, objects.storage());
    defer local.close() catch @panic("close failed");
    const store = local.store();
    const next: Backup.BackupId = .{ .value = id.value + 1 };

    _ = try volume.write(first, &a);
    _ = try volume.createSnapshot();
    _ = try volume.write(first, &b);
    var job = try Backup.begin(allocator, volume, store, id, null);
    defer job.abort() catch @panic("abort failed");
    try testing.expectError(error.BackupInProgress, Backup.begin(allocator, volume, store, next, null));
    try job.run();
    try Backup.verify(allocator, store, id);

    const key = Format.objectKey("obj", Format.hash(&a));
    try store.delete(&key);
    try store.put(&key, &c);
    var second = try Backup.begin(allocator, volume, store, next, null);
    defer second.abort() catch @panic("abort failed");
    try second.run();
    const manifest = try Backup.readManifest(allocator, store, next);
    try testing.expectEqual(1, manifest.snapshot_count);
    try testing.expectError(error.CorruptBackup, Backup.verify(allocator, store, next));
    try store.delete(&key);
    try store.put(&key, &a);
    const map_key = Format.objectKey("map", manifest.live.map_digest);
    try store.delete(&map_key);
    try store.put(&map_key, "short");
    try testing.expectError(error.CorruptBackup, Backup.verify(allocator, store, next));
}
