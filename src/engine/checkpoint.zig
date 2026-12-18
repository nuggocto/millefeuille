const std = @import("std");
const testing = std.testing;
const BlockMap = @import("block_map.zig");
const CowMap = @import("cow_map.zig");
const Lab = @import("lab.zig");
const Storage = @import("storage.zig");
const types = @import("types.zig");

const Header = [72]u8;
const Trailer = [32]u8;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const Blake3 = std.crypto.hash.Blake3;
const descriptor_size = 48;
const CatalogBytes = [16 + descriptor_size * types.max_snapshots]u8;
const Prefix = [@sizeOf(Header) + @sizeOf(CatalogBytes)]u8;

pub fn snapshotBytes(live_blocks: u64) u64 {
    return @sizeOf(Header) + BlockMap.Encoder.encodedSize(live_blocks) + @sizeOf(Trailer);
}

pub fn checkpointBytes(live_blocks: u64, snapshots: usize) u64 {
    return snapshotBytes(live_blocks) + 16 + snapshots * descriptor_size;
}

pub const Descriptor = struct {
    id: types.SnapshotId,
    created_seq: types.Sequence,
    map_digest: [32]u8,
};

pub const Catalog = struct {
    last_snapshot_id: types.SnapshotId = .{ .value = 0 },
    count: usize = 0,
    entries: [types.max_snapshots]Descriptor = undefined,

    fn valid(self: *const Catalog, sequence: types.Sequence) bool {
        if (self.count > types.max_snapshots) return false;

        var previous_id: u64 = 0;
        var previous_seq: u64 = 0;
        for (self.entries[0..self.count]) |entry| {
            if (entry.id.value <= previous_id or entry.id.value > self.last_snapshot_id.value or
                entry.created_seq.value < previous_seq or entry.created_seq.value > sequence.value) return false;

            previous_id = entry.id.value;
            previous_seq = entry.created_seq.value;
        }
        return true;
    }

    fn encode(self: *const Catalog, bytes: *CatalogBytes) []const u8 {
        std.mem.writeInt(u64, bytes[0..8], self.last_snapshot_id.value, .little);
        std.mem.writeInt(u64, bytes[8..16], self.count, .little);

        var cursor: usize = 16;
        for (self.entries[0..self.count]) |entry| {
            const dest = bytes[cursor..][0..descriptor_size];
            std.mem.writeInt(u64, dest[0..8], entry.id.value, .little);
            std.mem.writeInt(u64, dest[8..16], entry.created_seq.value, .little);
            @memcpy(dest[16..48], &entry.map_digest);
            cursor += descriptor_size;
        }
        return bytes[0..cursor];
    }

    fn decode(bytes: []const u8, sequence: types.Sequence) !Catalog {
        if (bytes.len < 16) return error.Corrupt;
        var result: Catalog = .{
            .last_snapshot_id = .{ .value = std.mem.readInt(u64, bytes[0..8], .little) },
            .count = std.mem.readInt(u64, bytes[8..16], .little),
        };
        if (result.count > types.max_snapshots or bytes.len != 16 + result.count * descriptor_size)
            return error.Corrupt;

        for (result.entries[0..result.count], 0..) |*entry, index| {
            const source = bytes[16 + index * descriptor_size ..][0..descriptor_size];
            entry.* = .{
                .id = .{ .value = std.mem.readInt(u64, source[0..8], .little) },
                .created_seq = .{ .value = std.mem.readInt(u64, source[8..16], .little) },
                .map_digest = source[16..48].*,
            };
        }

        if (!result.valid(sequence)) return error.Corrupt;
        return result;
    }

    pub fn rootDigest(self: *const Catalog, live: [32]u8) [32]u8 {
        if (self.last_snapshot_id.value == 0 and self.count == 0) return live;

        var buffer: CatalogBytes = undefined;
        var hash = Blake3.init(.{});
        hash.update("MILLROOT1");
        hash.update(&live);
        hash.update(self.encode(&buffer));

        var root: [32]u8 = undefined;
        hash.final(&root);
        return root;
    }
};

pub const Image = struct {
    map: CowMap,
    catalog: Catalog,
};

pub fn fileName(id: types.CheckpointId) [23:0]u8 {
    return Storage.numberedName("chk", id.value);
}

pub fn snapshotName(id: types.SnapshotId) [23:0]u8 {
    return Storage.numberedName("snp", id.value);
}

fn nameFor(id: anytype) [23:0]u8 {
    return if (@TypeOf(id) == types.SnapshotId) snapshotName(id) else fileName(id);
}

fn header(geometry: Lab.Geometry, id: anytype, sequence: types.Sequence, map_len: u64, version: u32) Header {
    var bytes: Header = undefined;
    @memcpy(bytes[0..8], if (@TypeOf(id) == types.SnapshotId) "MILLESNP" else "MILLECHK");
    std.mem.writeInt(u32, bytes[8..12], version, .little);
    @memcpy(bytes[12..28], &geometry.volume_id);
    std.mem.writeInt(u64, bytes[28..36], id.value, .little);
    std.mem.writeInt(u64, bytes[36..44], sequence.value, .little);
    std.mem.writeInt(u64, bytes[44..52], geometry.block_count, .little);
    std.mem.writeInt(u64, bytes[52..60], geometry.segment_max_bytes, .little);
    std.mem.writeInt(u64, bytes[60..68], map_len, .little);
    std.mem.writeInt(u32, bytes[68..72], Crc32c.hash(bytes[0..68]), .little);

    return bytes;
}

fn digest(prefix: []const u8, encoded: []const u8) Trailer {
    var hash = Blake3.init(.{});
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
    map: *const CowMap,
    catalog: *const Catalog,
) !void {
    if (!catalog.valid(sequence)) return error.InvalidCheckpoint;
    try writeFile(allocator, lab, id, sequence, map, catalog);
}

pub fn writeEncoded(
    lab: *const Lab,
    id: types.CheckpointId,
    sequence: types.Sequence,
    encoded: []const u8,
    catalog: *const Catalog,
) !void {
    if (!catalog.valid(sequence)) return error.InvalidCheckpoint;
    try writeEncodedFile(lab, id, sequence, encoded, catalog);
}

pub fn writeSnapshot(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    id: types.SnapshotId,
    sequence: types.Sequence,
    map: *const CowMap,
) !void {
    try writeFile(allocator, lab, id, sequence, map, null);
}

pub fn writeSnapshotEncoded(
    lab: *const Lab,
    id: types.SnapshotId,
    sequence: types.Sequence,
    encoded: []const u8,
) !void {
    try writeEncodedFile(lab, id, sequence, encoded, null);
}

fn writeFile(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    id: anytype,
    sequence: types.Sequence,
    map: *const CowMap,
    catalog: ?*const Catalog,
) !void {
    if (map.block_count != lab.geometry.block_count) return error.InvalidCheckpoint;
    const encoded = try map.encode(allocator);
    defer allocator.free(encoded);
    try writeEncodedFile(lab, id, sequence, encoded, catalog);
}

fn writeEncodedFile(
    lab: *const Lab,
    id: anytype,
    sequence: types.Sequence,
    encoded: []const u8,
    catalog: ?*const Catalog,
) !void {
    const storage = try lab.lockedStorage();
    if (id.value == 0) return error.InvalidCheckpoint;

    var buffer: Prefix = undefined;
    const prefix_len = @sizeOf(Header);
    buffer[0..prefix_len].* = header(lab.geometry, id, sequence, encoded.len, if (catalog == null) 1 else 2);
    const extra = if (catalog) |table| table.encode(buffer[prefix_len..]).len else 0;
    const prefix = buffer[0 .. prefix_len + extra];
    const trailer = digest(prefix, encoded);

    const file = try storage.createFile(&nameFor(id));
    {
        errdefer storage.closeFile(file) catch {};
        try storage.writeAll(file, prefix, 0);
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
) !Image {
    return readImage(allocator, lab, id, sequence, null);
}

pub fn readSnapshot(allocator: std.mem.Allocator, lab: *const Lab, descriptor: Descriptor) !CowMap {
    const image = try readImage(allocator, lab, descriptor.id, descriptor.created_seq, &descriptor.map_digest);
    return image.map;
}

fn readImage(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    id: anytype,
    sequence: types.Sequence,
    expected_map_digest: ?*const [32]u8,
) !Image {
    if (id.value == 0) return error.Corrupt;
    const storage = try lab.lockedStorage();
    const file = storage.openFile(&nameFor(id)) catch |err| switch (err) {
        error.FileNotFound, error.InvalidPath => return error.Corrupt,
        else => return err,
    };

    var image = readFile(allocator, lab, file, id, sequence, expected_map_digest) catch |err| {
        storage.closeFile(file) catch {};
        return switch (err) {
            error.Truncated => error.Corrupt,
            else => err,
        };
    };
    errdefer image.map.deinit();
    try storage.closeFile(file);
    return image;
}

fn readFile(
    allocator: std.mem.Allocator,
    lab: *const Lab,
    file: Storage.File,
    id: anytype,
    sequence: types.Sequence,
    expected_map_digest: ?*const [32]u8,
) !Image {
    const storage = lab.storage;
    const size = try storage.fileSize(file);
    const overhead = @sizeOf(Header) + @sizeOf(Trailer);
    if (size < overhead) return error.Corrupt;

    var buffer: Prefix = undefined;
    const base = buffer[0..@sizeOf(Header)];
    try storage.readExact(file, base, 0);
    const version = std.mem.readInt(u32, base[8..12], .little);
    if (version != 1 and (version != 2 or @TypeOf(id) != types.CheckpointId)) return error.Corrupt;

    const map_len = std.mem.readInt(u64, base[60..68], .little);
    const expected = header(lab.geometry, id, sequence, map_len, version);
    if (!std.mem.eql(u8, &expected, base) or map_len > size - overhead) return error.Corrupt;
    try BlockMap.checkEncodedLength(map_len, lab.geometry.block_count);

    const extra = size - overhead - map_len;
    if (extra > @sizeOf(CatalogBytes) or (version == 1 and extra != 0)) return error.Corrupt;
    const prefix = buffer[0 .. base.len + extra];
    if (extra > 0) try storage.readExact(file, prefix[base.len..], base.len);

    const encoded = try allocator.alloc(u8, map_len);
    defer allocator.free(encoded);
    var trailer: Trailer = undefined;
    try storage.readExact(file, encoded, prefix.len);
    try storage.readExact(file, &trailer, prefix.len + map_len);
    if (!std.mem.eql(u8, &trailer, &digest(prefix, encoded))) return error.Corrupt;

    const catalog: Catalog = if (version == 2) try Catalog.decode(prefix[base.len..], sequence) else .{};
    var map = try CowMap.decode(allocator, encoded, lab.geometry.block_count, lab.geometry.segment_max_bytes);
    errdefer map.deinit();
    if (expected_map_digest) |expected_digest| {
        if (!std.mem.eql(u8, encoded[encoded.len - expected_digest.len ..], expected_digest)) return error.Corrupt;
    }

    var iter = map.iterator();
    while (iter.next()) |entry| {
        if (entry.location.sequence.value > sequence.value) return error.Corrupt;
    }

    return .{ .map = map, .catalog = catalog };
}

const specimen: Lab.Geometry = .{ .volume_id = @splat(1), .block_count = 8 };
const first: types.CheckpointId = .{ .value = 1 };
const through: types.Sequence = .{ .value = 7 };

test "only canonical positive checkpoint names parse" {
    try testing.expectEqualStrings("chk-0000000000000001.mf", &fileName(first));
    const max: types.CheckpointId = .{ .value = std.math.maxInt(u64) };
    try testing.expectEqual(max.value, Storage.parseNumberedName("chk", &fileName(max)));

    for ([_][]const u8{
        "chk-0000000000000000.mf",
        "chk-000000000000000F.mf",
        "chk-0000000000000001.mf.tmp",
        "seg-0000000000000001.mf",
        "chk-1.mf",
    }) |name| try testing.expectEqual(@as(?u64, null), Storage.parseNumberedName("chk", name));
}

fn exerciseCheckpoint(storage: Storage) !void {
    const allocator = testing.allocator;
    var lab = try Lab.init(storage, allocator, specimen);
    defer lab.close() catch @panic("lock close failed");
    var map = try CowMap.init(allocator, specimen.block_count);
    defer map.deinit();
    try map.put(.{ .value = 6 }, .{ .segment_id = .{ .value = 2 }, .offset = 36, .sequence = through });

    try write(allocator, &lab, first, through, &map, &.{});
    var restored = try read(allocator, &lab, first, through);
    defer restored.map.deinit();
    try testing.expectEqual(map.digest(), restored.map.digest());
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

const test_storage = @import("test_storage.zig");

test "Linux checkpoint verifies identity, framing, map and trailer" {
    try test_storage.runPosix(exerciseCheckpoint);
}

test "simulated checkpoint verifies identity, framing, map and trailer" {
    try test_storage.runSim(17, exerciseCheckpoint);
}

test "catalog rejects duplicate, out-of-order and future roots and binds the high-water ID" {
    var table: Catalog = .{ .last_snapshot_id = .{ .value = 4 }, .count = 2 };
    table.entries[0] = .{ .id = .{ .value = 1 }, .created_seq = .{ .value = 3 }, .map_digest = @splat(1) };
    table.entries[1] = .{ .id = .{ .value = 3 }, .created_seq = through, .map_digest = @splat(2) };
    var buffer: CatalogBytes = undefined;
    const valid = table.encode(&buffer);
    const decoded = try Catalog.decode(valid, through);
    try testing.expectEqual(table.entries[0], decoded.entries[0]);
    try testing.expectEqual(table.entries[1], decoded.entries[1]);
    try testing.expectError(error.Corrupt, Catalog.decode(valid[0 .. valid.len - 1], through));
    try testing.expectError(error.Corrupt, Catalog.decode(valid, .{ .value = 6 }));

    for ([_]u64{ 0, 1, 5 }) |value| {
        var invalid = table;
        invalid.entries[1].id.value = value;
        try testing.expectError(error.Corrupt, Catalog.decode(invalid.encode(&buffer), through));
    }
    var backwards = table;
    backwards.entries[1].created_seq.value = 2;
    try testing.expectError(error.Corrupt, Catalog.decode(backwards.encode(&buffer), through));

    const live: [32]u8 = @splat(7);
    const expected = table.rootDigest(live);
    for (0..5) |field| {
        var changed = table;
        switch (field) {
            0 => changed.last_snapshot_id.value += 1,
            1 => changed.entries[0].id.value += 1,
            2 => changed.entries[0].created_seq.value += 1,
            3 => changed.entries[0].map_digest[0] ^= 1,
            4 => changed.count -= 1,
            else => unreachable,
        }
        try testing.expect(!std.mem.eql(u8, &expected, &changed.rootDigest(live)));
    }
    table.count = 0;
    try testing.expect(!std.mem.eql(u8, &live, &table.rootDigest(live)));
}

test "a version one checkpoint has no snapshot history" {
    var sim = @import("storage_sim.zig").init(testing.allocator, 21);
    defer sim.deinit();
    var lab = try Lab.init(sim.storage(), testing.allocator, specimen);
    defer lab.close() catch @panic("lock close failed");
    var map = try CowMap.init(testing.allocator, specimen.block_count);
    defer map.deinit();

    try writeFile(testing.allocator, &lab, first, through, &map, null);
    var image = try read(testing.allocator, &lab, first, through);
    defer image.map.deinit();
    try testing.expectEqual(0, image.catalog.count);
    try testing.expectEqual(0, image.catalog.last_snapshot_id.value);
    try testing.expectEqual(map.digest(), image.catalog.rootDigest(image.map.digest()));
}
