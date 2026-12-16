const std = @import("std");
const testing = std.testing;
const Storage = @import("storage.zig");
const PosixStorage = @import("storage_posix.zig");
const SimStorage = @import("storage_sim.zig");
const types = @import("types.zig");
const Record = @import("record.zig");
const Lab = @This();
const Capacity = @import("capacity.zig");

const marker_path = "volume.mf";
const lock_path = "lock.mf";
const magic = "MILLEVOL";
const version = 2;
pub const marker_size = 60;
const Header = [marker_size]u8;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const Geometry = struct {
    volume_id: types.VolumeId,
    block_count: u64 = types.default_specimen_blocks,
    segment_max_bytes: u64 = types.default_specimen_segment_bytes,
    capacity_bytes: u64 = 0,

    pub fn valid(self: Geometry) bool {
        return self.block_count > 0 and self.block_count <= std.math.maxInt(u64) / types.block_size and
            self.segment_max_bytes >= Record.write_size + Record.seal_size and
            self.segment_max_bytes <= std.math.maxInt(i64) and
            (self.capacity_bytes == 0 or (self.capacity_bytes > Capacity.reserveBytes(self) and
                self.capacity_bytes >= Capacity.minRequiredCapacity(self)));
    }

    fn encode(self: Geometry) Header {
        var bytes: Header = undefined;
        @memcpy(bytes[0..8], magic);
        std.mem.writeInt(u32, bytes[8..12], version, .little);
        @memcpy(bytes[12..28], &self.volume_id);
        std.mem.writeInt(u32, bytes[28..32], types.block_size, .little);
        std.mem.writeInt(u64, bytes[32..40], self.block_count, .little);
        std.mem.writeInt(u64, bytes[40..48], self.segment_max_bytes, .little);
        std.mem.writeInt(u64, bytes[48..56], self.capacity_bytes, .little);
        std.mem.writeInt(u32, bytes[56..60], Crc32c.hash(bytes[0..56]), .little);

        return bytes;
    }

    fn decode(bytes: []const u8) !Geometry {
        const legacy = bytes.len == 52;
        const end = bytes.len - 4;
        if (!std.mem.eql(u8, bytes[0..8], magic) or
            std.mem.readInt(u32, bytes[8..12], .little) != @as(u32, if (legacy) 1 else version) or
            std.mem.readInt(u32, bytes[28..32], .little) != types.block_size or
            std.mem.readInt(u32, bytes[end..][0..4], .little) != Crc32c.hash(bytes[0..end])) return error.Corrupt;

        const geometry: Geometry = .{
            .volume_id = bytes[12..28].*,
            .block_count = std.mem.readInt(u64, bytes[32..40], .little),
            .segment_max_bytes = std.mem.readInt(u64, bytes[40..48], .little),
            .capacity_bytes = if (legacy) 0 else std.mem.readInt(u64, bytes[48..56], .little),
        };

        if (!geometry.valid()) return error.Corrupt;
        return geometry;
    }
};

storage: Storage,
geometry: Geometry,
lock_file: ?Storage.File,

fn acquire(storage: Storage, file: Storage.File) !void {
    storage.lockExclusive(file) catch |err| switch (err) {
        error.WouldBlock => return error.VolumeLocked,
        else => return err,
    };
}

pub fn init(storage: Storage, allocator: std.mem.Allocator, geometry: Geometry) !Lab {
    if (!geometry.valid()) return error.InvalidGeometry;

    const names = try storage.listDir(allocator);
    defer allocator.free(names);
    if (names.len != 0) return error.DirectoryNotEmpty;

    const lock = try storage.createFile(lock_path);
    errdefer storage.closeFile(lock) catch {};
    try acquire(storage, lock);

    const marker = try storage.createFile(marker_path);
    {
        errdefer storage.closeFile(marker) catch {};
        try storage.writeAll(marker, &geometry.encode(), 0);
        try Storage.requireSync(storage.fsyncFile(marker));
        try Storage.requireSync(storage.fsyncDir());
    }
    try storage.closeFile(marker);

    return .{ .storage = storage, .geometry = geometry, .lock_file = lock };
}

fn requiredFile(storage: Storage, path: [:0]const u8) !Storage.File {
    return storage.openFile(path) catch |err| switch (err) {
        error.FileNotFound, error.InvalidPath => error.InvalidVolume,
        else => err,
    };
}

fn readMarker(storage: Storage) !Geometry {
    const marker = try requiredFile(storage, marker_path);
    var bytes: Header = undefined;
    const size = blk: {
        errdefer storage.closeFile(marker) catch {};
        const len = try storage.fileSize(marker);
        if (len != 52 and len != bytes.len) return error.Corrupt;
        storage.readExact(marker, bytes[0..len], 0) catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
            else => return err,
        };
        break :blk len;
    };
    try storage.closeFile(marker);

    return Geometry.decode(bytes[0..size]);
}

pub fn open(storage: Storage) !Lab {
    const geometry = try readMarker(storage);
    const lock = try requiredFile(storage, lock_path);
    errdefer storage.closeFile(lock) catch {};
    try acquire(storage, lock);

    return .{ .storage = storage, .geometry = geometry, .lock_file = lock };
}

pub fn reset(storage: Storage, allocator: std.mem.Allocator) !void {
    var lab = try open(storage);
    defer lab.close() catch {};

    const names = try storage.listDir(allocator);
    defer allocator.free(names);
    for (names) |*name| {
        const path = name.slice();
        if ((try storage.statPath(path)).kind != .regular) return error.UnsafePath;
        if (std.mem.eql(u8, path, marker_path) or std.mem.eql(u8, path, lock_path) or
            std.mem.eql(u8, path, "manifest.mf") or std.mem.eql(u8, path, "restore.tmp") or
            std.mem.eql(u8, path, "replica.mf") or std.mem.eql(u8, path, "replica.tmp") or
            Storage.parseNumberedName("seg", path) != null or
            Storage.parseNumberedName("chk", path) != null or
            Storage.parseNumberedName("snp", path) != null) continue;
        return error.UnsafePath;
    }

    for (names) |*name| {
        const path = name.slice();
        if (std.mem.eql(u8, path, marker_path) or std.mem.eql(u8, path, lock_path)) continue;
        try storage.unlink(path);
    }
    try storage.unlink(marker_path);
    try storage.unlink(lock_path);
    try Storage.requireSync(storage.fsyncDir());
}

pub fn lockedStorage(self: *const Lab) !Storage {
    if (self.lock_file == null) return error.InvalidVolume;
    return self.storage;
}

pub fn unlink(self: *const Lab, path: [:0]const u8) !void {
    const storage = try self.lockedStorage();
    if (std.mem.eql(u8, path, lock_path) or std.mem.eql(u8, path, marker_path)) return error.UnsafePath;

    const current = try readMarker(storage);
    if (!std.meta.eql(current, self.geometry)) return error.InvalidVolume;
    if ((try storage.statPath(path)).kind != .regular) return error.UnsafePath;

    try storage.unlink(path);
}

pub fn close(self: *Lab) !void {
    const file = self.lock_file orelse return;
    self.lock_file = null;
    try self.storage.closeFile(file);
}

const specimen: Geometry = .{ .volume_id = @splat(0x43) };

fn exerciseGuard(storage: Storage) !void {
    try testing.expectError(error.InvalidVolume, open(storage));
    var owner = try init(storage, testing.allocator, specimen);
    try testing.expectError(error.DirectoryNotEmpty, init(storage, testing.allocator, specimen));
    try testing.expectError(error.VolumeLocked, open(storage));
    try owner.close();
    try testing.expectError(error.InvalidVolume, owner.lockedStorage());

    var reopened = try open(storage);
    try testing.expectEqualDeep(specimen, reopened.geometry);
    try testing.expectError(error.UnsafePath, reopened.unlink(lock_path));
    try testing.expectError(error.UnsafePath, reopened.unlink(marker_path));
    try storage.closeFile(try storage.createFile("unused"));
    try reopened.unlink("unused");
    try testing.expectError(error.FileNotFound, storage.statPath("unused"));

    try storage.closeFile(try storage.createFile("preserved"));
    const marker = try storage.openFile(marker_path);
    try storage.writeAll(marker, "x", 12);
    try storage.closeFile(marker);
    try testing.expectError(error.Corrupt, reopened.unlink("preserved"));
    _ = try storage.statPath("preserved");
    try reopened.close();
    try testing.expectError(error.Corrupt, open(storage));
}

test "Linux lab guard validates the marker and owns the exclusive lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    const dir = try PosixStorage.openLabDir(path);
    defer dir.close(testing.io);

    var posix: PosixStorage = .{ .dir = dir };
    try exerciseGuard(posix.storage());
}

test "Linux refuses symlinks, device nodes and regular files as lab directories" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    const storage = posix.storage();
    try storage.closeFile(try storage.createFile("ordinary"));
    try testing.expectError(error.DirectoryNotEmpty, init(storage, testing.allocator, specimen));

    const linux = std.os.linux;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat(".", tmp.dir.handle, "alias")));
    try testing.expectError(error.UnsafePath, PosixStorage.openLabDir("/dev/null"));
    for ([_][]const u8{ "alias", "alias/.", "ordinary" }) |entry| {
        var buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, entry }, 0);
        try testing.expectError(error.UnsafePath, PosixStorage.openLabDir(path));
    }
}

test "simulated lab enforces the marker and exclusive lock" {
    var sim = SimStorage.init(testing.allocator, 9);
    defer sim.deinit();
    try exerciseGuard(sim.storage());
}

test "initialization requires directory sync and a crash releases the lock" {
    var sim = SimStorage.init(testing.allocator, 7);
    defer sim.deinit();
    const storage = sim.storage();

    sim.crash_at = 7;
    try testing.expectError(error.PowerLoss, init(storage, testing.allocator, specimen));
    try testing.expectError(error.InvalidVolume, open(storage));

    _ = try init(storage, testing.allocator, specimen);
    sim.crash();
    var recovered = try open(storage);
    try testing.expectEqualDeep(specimen, recovered.geometry);
    try recovered.close();
}

test "invalid geometry cannot initialize a volume or pass marker validation" {
    var sim = SimStorage.init(testing.allocator, 17);
    defer sim.deinit();
    const storage = sim.storage();

    var invalid = specimen;
    invalid.segment_max_bytes = Record.write_size + Record.seal_size - 1;
    try testing.expectError(error.InvalidGeometry, init(storage, testing.allocator, invalid));

    var owner = try init(storage, testing.allocator, specimen);
    try owner.close();
    const file = try storage.openFile(marker_path);
    for ([_]usize{ 0, 8, 28 }) |offset| {
        var bytes = specimen.encode();
        bytes[offset] ^= 1;
        std.mem.writeInt(u32, bytes[56..60], Crc32c.hash(bytes[0..56]), .little);
        try storage.writeAll(file, &bytes, 0);
        try testing.expectError(error.Corrupt, open(storage));
    }

    try storage.writeAll(file, &invalid.encode(), 0);
    try testing.expectError(error.Corrupt, open(storage));
    try storage.ftruncate(file, 8);
    try testing.expectError(error.Corrupt, open(storage));
    try storage.closeFile(file);
}

test "version one markers reopen as unbounded and capacity corruption fails closed" {
    var sim = SimStorage.init(testing.allocator, 49);
    defer sim.deinit();
    const storage = sim.storage();
    var owner = try init(storage, testing.allocator, specimen);
    try owner.close();

    const file = try storage.openFile(marker_path);
    defer storage.closeFile(file) catch @panic("close failed");
    var bytes = specimen.encode();
    bytes[48] ^= 1;
    try storage.writeAll(file, &bytes, 0);
    try testing.expectError(error.Corrupt, open(storage));

    std.mem.writeInt(u32, bytes[8..12], 1, .little);
    std.mem.writeInt(u32, bytes[48..52], Crc32c.hash(bytes[0..48]), .little);
    try storage.writeAll(file, bytes[0..52], 0);
    try storage.ftruncate(file, 52);
    var legacy = try open(storage);
    defer legacy.close() catch @panic("close failed");
    try testing.expectEqual(specimen, legacy.geometry);
}

test "reset refuses an unmarked, locked or mixed directory before deleting any lab files" {
    var sim = SimStorage.init(testing.allocator, 92);
    defer sim.deinit();
    const storage = sim.storage();
    try testing.expectError(error.InvalidVolume, reset(storage, testing.allocator));
    var lab = try init(storage, testing.allocator, specimen);
    try testing.expectError(error.VolumeLocked, reset(storage, testing.allocator));
    const segment = Storage.numberedName("seg", 1);
    try storage.closeFile(try storage.createFile(&segment));
    try storage.closeFile(try storage.createFile("keep"));
    try lab.close();

    try testing.expectError(error.UnsafePath, reset(storage, testing.allocator));
    _ = try storage.statPath(&segment);
    _ = try storage.statPath("keep");
    try storage.unlink("keep");
    try reset(storage, testing.allocator);
    const names = try storage.listDir(testing.allocator);
    defer testing.allocator.free(names);
    try testing.expectEqual(0, names.len);
}
