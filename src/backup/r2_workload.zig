const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ObjectStore = @import("object_store.zig");
const Backup = @import("backup.zig");
const Format = @import("backup_format.zig");
const Volume = @import("../engine/volume.zig");
const Posix = @import("../engine/storage_posix.zig");
const Storage = @import("../engine/storage.zig");
const types = @import("../engine/types.zig");

pub const Report = struct {
    uploaded: usize = 0,
    deleted: usize = 0,
    cleanup_failures: usize = 0,
};

const Tracked = struct {
    inner: ObjectStore,
    report: *Report,
    keys: [32]Storage.Name = undefined,
    count: usize = 0,

    fn store(self: *Tracked) ObjectStore {
        return .{
            .context = self,
            .vtable = &.{ .put = put, .get = get, .exists = exists, .delete = delete },
        };
    }

    fn from(ctx: *anyopaque) *Tracked {
        return @ptrCast(@alignCast(ctx));
    }

    fn put(ctx: *anyopaque, key: []const u8, data: []const u8) !void {
        const self = from(ctx);
        if (self.count == self.keys.len) return error.DrillLimit;
        self.keys[self.count] = try Storage.Name.init(key);
        self.count += 1;
        self.inner.put(key, data) catch |err| {
            if (err == error.ObjectAlreadyExists) self.count -= 1;
            return err;
        };
        self.report.uploaded += 1;
    }

    fn exists(ctx: *anyopaque, key: []const u8) !bool {
        const self = from(ctx);
        if (!try self.inner.exists(key)) return false;
        for (self.keys[0..self.count]) |*name| {
            if (std.mem.eql(u8, key, name.slice())) return true;
        }
        return error.PrefixOccupied;
    }

    fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) ![]u8 {
        return from(ctx).inner.get(allocator, key);
    }

    fn delete(ctx: *anyopaque, key: []const u8) !void {
        try from(ctx).inner.delete(key);
    }

    fn cleanup(self: *Tracked) void {
        var index = self.count;
        while (index > 0) {
            index -= 1;
            const key = self.keys[index].slice();
            self.inner.delete(key) catch |err| {
                self.report.cleanup_failures += 1;
                std.debug.print("Cleanup failed for {s} ({t})\n", .{ key, err });
                continue;
            };
            self.report.deleted += 1;
        }
    }
};

const id: Backup.BackupId = .{ .value = 1 };
const epoch: types.WriteEpoch = .{ .value = 3 };
const first: types.BlockId = .{ .value = 0 };
const last: types.BlockId = .{ .value = 7 };
const a: types.Block = @splat(0xa7);
const b: types.Block = @splat(0x35);

fn reject(allocator: Allocator, storage: Storage, store: ObjectStore, backup_id: Backup.BackupId, expected: anyerror) !void {
    const volume = Backup.restore(allocator, storage, store, backup_id) catch |err| {
        if (err == expected) return;
        return err;
    };
    try volume.close();
    return error.InvalidBackupAccepted;
}

fn exercise(allocator: Allocator, io: Io, dir: Io.Dir, store: ObjectStore) !void {
    try dir.createDir(io, "source", .fromMode(0o700));
    try dir.createDir(io, "target", .fromMode(0o700));
    try dir.createDir(io, "rejected", .fromMode(0o700));
    var source: Posix = .{ .dir = try dir.openDir(io, "source", .{ .iterate = true }) };
    defer source.dir.close(io);
    var target: Posix = .{ .dir = try dir.openDir(io, "target", .{ .iterate = true }) };
    defer target.dir.close(io);
    var rejected: Posix = .{ .dir = try dir.openDir(io, "rejected", .{ .iterate = true }) };
    defer rejected.dir.close(io);

    const volume = try Volume.init(allocator, source.storage(), .{
        .volume_id = @splat(0x25),
        .block_count = 8,
        .segment_max_bytes = 65536,
    });
    defer volume.close() catch @panic("close failed");
    try volume.adoptEpoch(epoch);
    _ = try volume.writeWithEpoch(epoch, first, &a);
    const one = try volume.createSnapshotWithEpoch(epoch);
    const removed = try volume.createSnapshotWithEpoch(epoch);
    try volume.deleteSnapshotWithEpoch(epoch, removed);
    _ = try volume.writeWithEpoch(epoch, last, &b);
    const three = try volume.createSnapshotWithEpoch(epoch);
    _ = try volume.discardWithEpoch(epoch, first);
    const live = try volume.logicalDigest();
    const snapshots = [_][32]u8{ try volume.snapshotLogicalDigest(one), try volume.snapshotLogicalDigest(three) };

    var job = try Backup.begin(allocator, volume, store, id, epoch);
    defer job.abort() catch |err| std.debug.print("Backup abort failed ({t})\n", .{err});
    for (0..8) |_| _ = try job.step();
    try reject(allocator, rejected.storage(), store, id, error.BackupIncomplete);

    _ = try volume.writeWithEpoch(epoch, first, &b);
    _ = try volume.discardWithEpoch(epoch, last);
    try volume.deleteSnapshotWithEpoch(epoch, one);
    try job.run();

    const restored = try Backup.restore(allocator, target.storage(), store, id);
    try restored.close();
    const reopened = try Volume.open(allocator, target.storage());
    defer reopened.close() catch @panic("close failed");
    if (reopened.writeEpoch().value != epoch.value or reopened.last_snapshot_id.value != three.value or
        reopened.snapshotCount() != 2 or !std.mem.eql(u8, &live, &try reopened.logicalDigest())) return error.RestoreMismatch;

    var ids: [2]types.SnapshotId = undefined;
    _ = try reopened.snapshotIds(&ids);
    for (ids, [_]types.SnapshotId{ one, three }, snapshots) |actual, expected, digest| {
        if (actual.value != expected.value or !std.mem.eql(u8, &digest, &try reopened.snapshotLogicalDigest(actual)))
            return error.RestoreMismatch;
    }

    var broken = try Backup.readManifest(allocator, store, id);
    broken.backup_id = .{ .value = 2 };
    const key = Format.manifestKey(broken.backup_id);
    if (try store.exists(&key)) return error.PrefixOccupied;
    var buffer: Backup.Manifest.Buffer = undefined;
    const bytes = broken.encode(&buffer);
    buffer[bytes.len - 1] ^= 1;
    try store.put(&key, bytes);
    try reject(allocator, rejected.storage(), store, broken.backup_id, error.CorruptBackup);
}

pub fn run(allocator: Allocator, io: Io, dir: Io.Dir, store: ObjectStore, report: *Report) !void {
    report.* = .{};
    var tracked: Tracked = .{ .inner = store, .report = report };
    {
        defer tracked.cleanup();
        try exercise(allocator, io, dir, tracked.store());
    }
    if (report.cleanup_failures != 0) return error.CleanupFailed;
}
