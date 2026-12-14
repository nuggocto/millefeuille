const std = @import("std");
const testing = std.testing;
const BlockMap = @import("block_map.zig");
const Lab = @import("lab.zig");
const Storage = @import("storage.zig");
const types = @import("types.zig");

const Header = [72]u8;
const Trailer = [32]u8;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub fn fileName(id: types.CheckpointId) [23:0]u8 {
    return Storage.numberedName("chk", id.value);
}

pub fn parseName(name: []const u8) !types.CheckpointId {
    return .{ .value = Storage.parseNumberedName("chk", name) orelse return error.InvalidCheckpointName };
}

fn header(geometry: Lab.Geometry, id: types.CheckpointId, sequence: types.Sequence, map_len: u64) Header {
    var bytes: Header = undefined;
    @memcpy(bytes[0..8], "MILLECHK");
    std.mem.writeInt(u32, bytes[8..12], 1, .little);
    @memcpy(bytes[12..28], &geometry.volume_id);
    std.mem.writeInt(u64, bytes[28..36], id.value, .little);
    std.mem.writeInt(u64, bytes[36..44], sequence.value, .little);
    std.mem.writeInt(u64, bytes[44..52], geometry.block_count, .little);
    std.mem.writeInt(u64, bytes[52..60], geometry.segment_max_bytes, .little);
    std.mem.writeInt(u64, bytes[60..68], map_len, .little);
    std.mem.writeInt(u32, bytes[68..72], Crc32c.hash(bytes[0..68]), .little);

    return bytes;
}

fn digest(prefix: *const Header, encoded: []const u8) Trailer {
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(prefix);
    hash.update(encoded);

    var trailer: Trailer = undefined;
    hash.final(&trailer);
    return trailer;
}

pub fn write(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    id: types.CheckpointId,
    sequence: types.Sequence,
    map: *const BlockMap,
) !void {
    const storage = try lab.lockedStorage();
    if (id.value == 0 or map.entries.len != lab.geometry.block_count) return error.InvalidCheckpoint;

    const encoded = try map.encode(allocator);
    defer allocator.free(encoded);
    const prefix = header(lab.geometry, id, sequence, encoded.len);
    const trailer = digest(&prefix, encoded);

    const file = try storage.createFile(&fileName(id));
    {
        errdefer storage.closeFile(file) catch {};
        try storage.writeAll(file, &prefix, 0);
        try storage.writeAll(file, encoded, prefix.len);
        try storage.writeAll(file, &trailer, prefix.len + encoded.len);
        try Storage.requireSync(storage.fsyncFile(file));
        try Storage.requireSync(storage.fsyncDir());
    }
    try storage.closeFile(file);
}

pub fn read(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    id: types.CheckpointId,
    sequence: types.Sequence,
) !BlockMap {
    if (id.value == 0) return error.Corrupt;
    const storage = try lab.lockedStorage();
    const file = storage.openFile(&fileName(id)) catch |err| switch (err) {
        error.FileNotFound, error.InvalidPath => return error.Corrupt,
        else => return err,
    };

    var map = readFile(allocator, lab, file, id, sequence) catch |err| {
        storage.closeFile(file) catch {};
        return switch (err) {
            error.Truncated => error.Corrupt,
            else => err,
        };
    };
    errdefer map.deinit();
    try storage.closeFile(file);
    return map;
}

fn readFile(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    file: Storage.File,
    id: types.CheckpointId,
    sequence: types.Sequence,
) !BlockMap {
    const storage = lab.storage;
    const size = try storage.fileSize(file);
    const overhead = @sizeOf(Header) + @sizeOf(Trailer);
    if (size < overhead) return error.Corrupt;

    const map_len = size - overhead;
    try BlockMap.checkEncodedLength(map_len, lab.geometry.block_count);
    var prefix: Header = undefined;
    try storage.readExact(file, &prefix, 0);
    const expected = header(lab.geometry, id, sequence, map_len);
    if (!std.mem.eql(u8, &expected, &prefix)) return error.Corrupt;

    const encoded = try allocator.alloc(u8, map_len);
    defer allocator.free(encoded);
    var trailer: Trailer = undefined;
    try storage.readExact(file, encoded, prefix.len);
    try storage.readExact(file, &trailer, prefix.len + map_len);
    if (!std.mem.eql(u8, &trailer, &digest(&prefix, encoded))) return error.Corrupt;

    var map = try BlockMap.decode(allocator, encoded, lab.geometry.block_count, lab.geometry.segment_max_bytes);
    errdefer map.deinit();
    for (map.entries) |entry| {
        const location = entry orelse continue;
        if (location.sequence.value > sequence.value) return error.Corrupt;
    }

    return map;
}

const specimen: Lab.Geometry = .{ .volume_id = @splat(1), .block_count = 8 };
const first: types.CheckpointId = .{ .value = 1 };
const through: types.Sequence = .{ .value = 7 };

test "only canonical positive checkpoint names parse" {
    try testing.expectEqualStrings("chk-0000000000000001.mf", &fileName(first));
    const max: types.CheckpointId = .{ .value = std.math.maxInt(u64) };
    try testing.expectEqual(max, try parseName(&fileName(max)));

    for ([_][]const u8{
        "chk-0000000000000000.mf",
        "chk-000000000000000F.mf",
        "chk-0000000000000001.mf.tmp",
        "seg-0000000000000001.mf",
        "chk-1.mf",
    }) |name| try testing.expectError(error.InvalidCheckpointName, parseName(name));
}

fn exerciseCheckpoint(storage: Storage) !void {
    const allocator = testing.allocator;
    var lab = try Lab.init(storage, allocator, specimen);
    defer lab.close() catch @panic("lock close failed");
    var map = try BlockMap.init(allocator, specimen.block_count);
    defer map.deinit();
    try map.put(.{ .value = 6 }, .{ .segment_id = .{ .value = 2 }, .offset = 36, .sequence = through });

    try write(allocator, &lab, first, through, &map);
    var restored = try read(allocator, &lab, first, through);
    defer restored.deinit();
    try testing.expectEqualDeep(map.entries, restored.entries);
    try testing.expectError(error.Corrupt, read(allocator, &lab, first, .{ .value = 8 }));

    const second: types.CheckpointId = .{ .value = 2 };
    try storage.rename(&fileName(first), &fileName(second));
    try testing.expectError(error.Corrupt, read(allocator, &lab, first, through));
    try testing.expectError(error.Corrupt, read(allocator, &lab, second, through));
    try storage.rename(&fileName(second), &fileName(first));

    const file = try storage.openFile(&fileName(first));
    defer storage.closeFile(file) catch @panic("checkpoint close failed");
    const size = try storage.fileSize(file);
    for ([_]u64{ 12, 68, 80, size - 1 }) |offset| {
        var byte: [1]u8 = undefined;
        try storage.readExact(file, &byte, offset);
        try storage.writeAll(file, &.{byte[0] ^ 1}, offset);
        try testing.expectError(error.Corrupt, read(allocator, &lab, first, through));
        try storage.writeAll(file, &byte, offset);
    }

    try storage.ftruncate(file, size - 1);
    try testing.expectError(error.Corrupt, read(allocator, &lab, first, through));
}

test "Linux checkpoint verifies identity, framing, map and trailer" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: @import("storage_posix.zig") = .{ .dir = tmp.dir };
    try exerciseCheckpoint(posix.storage());
}

test "simulated checkpoint verifies identity, framing, map and trailer" {
    var sim = @import("storage_sim.zig").init(testing.allocator, 17);
    defer sim.deinit();
    try exerciseCheckpoint(sim.storage());
}
