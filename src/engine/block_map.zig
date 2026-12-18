const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Record = @import("record.zig");
const BlockMap = @This();
const Blake3 = std.crypto.hash.Blake3;

const magic = "MFMAP001";
const header_size = 16;
const entry_size = 32;
const digest_size = 32;

pub fn checkEncodedLength(len: u64, block_count: u64) !void {
    if (len < header_size + digest_size) return error.Truncated;

    const bytes = len - header_size - digest_size;
    if (bytes % entry_size != 0) return error.Truncated;
    if (bytes / entry_size > block_count) return error.Corrupt;
}

pub const Location = struct {
    segment_id: types.SegmentId,
    offset: u64,
    sequence: types.Sequence,

    pub const empty: Location = .{
        .segment_id = .{ .value = 0 },
        .offset = 0,
        .sequence = .{ .value = 0 },
    };

    pub fn isEmpty(self: Location) bool {
        return self.segment_id.value == 0;
    }

    pub fn valid(self: Location, segment_max_bytes: u64) bool {
        const required = Record.write_size + Record.seal_size;
        return self.segment_id.value != 0 and self.sequence.value != 0 and
            segment_max_bytes >= required and self.offset <= segment_max_bytes - required;
    }
};

allocator: std.mem.Allocator,
entries: []?Location,

pub fn init(allocator: std.mem.Allocator, block_count: u64) !BlockMap {
    const entries = try allocator.alloc(?Location, block_count);
    @memset(entries, null);

    return .{ .allocator = allocator, .entries = entries };
}

pub fn deinit(self: *BlockMap) void {
    self.allocator.free(self.entries);
}

pub fn get(self: *const BlockMap, block: types.BlockId) !?Location {
    if (block.value >= self.entries.len) return error.OutOfBounds;
    return self.entries[block.value];
}

pub fn put(self: *BlockMap, block: types.BlockId, location: Location) !void {
    if (block.value >= self.entries.len) return error.OutOfBounds;
    if (!location.valid(std.math.maxInt(i64))) return error.InvalidLocation;

    self.entries[block.value] = location;
}

pub fn discard(self: *BlockMap, block: types.BlockId) !void {
    if (block.value >= self.entries.len) return error.OutOfBounds;

    self.entries[block.value] = null;
}

pub fn clear(self: *BlockMap) void {
    @memset(self.entries, null);
}

pub fn clone(self: *const BlockMap, allocator: std.mem.Allocator) !BlockMap {
    return .{ .allocator = allocator, .entries = try allocator.dupe(?Location, self.entries) };
}

pub const Encoder = struct {
    hash: Blake3,
    output: ?[]u8,
    cursor: usize = header_size,

    pub fn encodedSize(live_blocks: usize) usize {
        return header_size + live_blocks * entry_size + digest_size;
    }

    pub fn start(block_count: u64, output: ?[]u8) Encoder {
        var header: [header_size]u8 = undefined;
        @memcpy(header[0..8], magic);
        std.mem.writeInt(u64, header[8..16], block_count, .little);

        var hash = Blake3.init(.{});
        hash.update(&header);
        if (output) |bytes| @memcpy(bytes[0..header_size], &header);

        return .{ .hash = hash, .output = output };
    }

    fn addLocation(self: *Encoder, block_id: u64, location: Location) void {
        var encoded: [entry_size]u8 = undefined;
        std.mem.writeInt(u64, encoded[0..8], block_id, .little);
        std.mem.writeInt(u64, encoded[8..16], location.segment_id.value, .little);
        std.mem.writeInt(u64, encoded[16..24], location.offset, .little);
        std.mem.writeInt(u64, encoded[24..32], location.sequence.value, .little);

        self.hash.update(&encoded);
        if (self.output) |bytes| @memcpy(bytes[self.cursor..][0..entry_size], &encoded);
        self.cursor += entry_size;
    }

    pub fn addEntries(self: *Encoder, first_block: u64, entries: []const ?Location) void {
        for (entries, 0..) |entry, index| {
            const location = entry orelse continue;
            self.addLocation(first_block + index, location);
        }
    }

    pub fn addLocations(self: *Encoder, first_block: u64, entries: []const Location) void {
        for (entries, 0..) |location, index| {
            if (location.isEmpty()) continue;
            self.addLocation(first_block + index, location);
        }
    }

    pub fn finish(self: *Encoder) [digest_size]u8 {
        var root: [digest_size]u8 = undefined;
        self.hash.final(&root);
        if (self.output) |bytes| @memcpy(bytes[self.cursor..], &root);
        return root;
    }
};

fn serialize(self: *const BlockMap, output: ?[]u8) [digest_size]u8 {
    var encoder = Encoder.start(self.entries.len, output);
    encoder.addEntries(0, self.entries);
    return encoder.finish();
}

pub fn digest(self: *const BlockMap) [digest_size]u8 {
    return self.serialize(null);
}

pub fn encode(self: *const BlockMap, allocator: std.mem.Allocator) ![]u8 {
    var count: usize = 0;
    for (self.entries) |entry| {
        if (entry != null) count += 1;
    }

    const bytes = try allocator.alloc(u8, Encoder.encodedSize(count));
    _ = self.serialize(bytes);
    return bytes;
}

pub fn decode(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    block_count: u64,
    segment_max_bytes: u64,
) !BlockMap {
    return decodeAs(BlockMap, allocator, bytes, block_count, segment_max_bytes);
}

pub fn decodeAs(
    comptime Map: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    block_count: u64,
    segment_max_bytes: u64,
) !Map {
    try checkEncodedLength(bytes.len, block_count);
    const end = bytes.len - digest_size;

    if (!std.mem.eql(u8, bytes[0..8], magic) or
        std.mem.readInt(u64, bytes[8..16], .little) != block_count) return error.Corrupt;

    var root: [digest_size]u8 = undefined;
    Blake3.hash(bytes[0..end], &root, .{});
    if (!std.mem.eql(u8, &root, bytes[end..])) return error.Corrupt;

    var map = try Map.init(allocator, block_count);
    errdefer map.deinit();

    var next_index: u64 = 0;
    var cursor: usize = header_size;
    while (cursor < end) : (cursor += entry_size) {
        const entry = bytes[cursor..][0..entry_size];
        const index = std.mem.readInt(u64, entry[0..8], .little);
        if (index < next_index or index >= block_count) return error.Corrupt;

        const location: Location = .{
            .segment_id = .{ .value = std.mem.readInt(u64, entry[8..16], .little) },
            .offset = std.mem.readInt(u64, entry[16..24], .little),
            .sequence = .{ .value = std.mem.readInt(u64, entry[24..32], .little) },
        };
        if (!location.valid(@min(segment_max_bytes, std.math.maxInt(i64)))) return error.Corrupt;

        try map.put(.{ .value = index }, location);
        next_index = index + 1;
    }

    return map;
}

const example: Location = .{
    .segment_id = .{ .value = 3 },
    .offset = Record.discard_size,
    .sequence = .{ .value = 6 },
};

test "map updates, discards and clear leave a clone unchanged" {
    var map = try init(testing.allocator, 8);
    defer map.deinit();
    const id: types.BlockId = .{ .value = 7 };
    const outside: types.BlockId = .{ .value = 8 };
    try testing.expectEqual(null, try map.get(id));
    try testing.expectError(error.OutOfBounds, map.get(outside));
    try testing.expectError(error.OutOfBounds, map.put(outside, example));
    try testing.expectError(error.OutOfBounds, map.discard(outside));

    try map.put(id, example);
    var snapshot = try map.clone(testing.allocator);
    defer snapshot.deinit();

    try map.discard(id);
    try testing.expectEqual(null, try map.get(id));
    try map.put(id, example);
    map.clear();
    try testing.expectEqual(null, try map.get(id));
    try testing.expectEqualDeep(@as(?Location, example), try snapshot.get(id));
}

test "map serialization is canonical and checks block and segment bounds" {
    var map = try init(testing.allocator, 8);
    defer map.deinit();
    try map.put(.{ .value = 7 }, example);
    var first = example;
    first.sequence.value = 1;
    first.offset = 0;
    try map.put(.{ .value = 0 }, first);

    const encoded = try map.encode(testing.allocator);
    defer testing.allocator.free(encoded);
    const limit = types.default_specimen_segment_bytes;
    var restored = try decode(testing.allocator, encoded, 8, limit);
    defer restored.deinit();

    try testing.expectEqualDeep(map.entries, restored.entries);
    try testing.expectEqual(map.digest(), restored.digest());
    try testing.expectError(error.Corrupt, decode(testing.allocator, encoded, 7, limit));
    try testing.expectError(error.Corrupt, decode(testing.allocator, encoded, 8, Record.write_size + Record.seal_size));
    try testing.expectError(error.Truncated, decode(testing.allocator, encoded[0 .. encoded.len - 1], 8, limit));

    map.clear();
    try map.put(.{ .value = 0 }, first);
    try map.put(.{ .value = 7 }, example);
    const reordered = try map.encode(testing.allocator);
    defer testing.allocator.free(reordered);
    try testing.expectEqualSlices(u8, encoded, reordered);

    encoded[header_size] ^= 1;
    try testing.expectError(error.Corrupt, decode(testing.allocator, encoded, 8, limit));
    encoded[header_size] ^= 1;

    const end = encoded.len - digest_size;
    for ([_]u64{ 0, 8 }) |index| {
        std.mem.writeInt(u64, encoded[header_size + entry_size ..][0..8], index, .little);
        Blake3.hash(encoded[0..end], encoded[end..], .{});
        try testing.expectError(error.Corrupt, decode(testing.allocator, encoded, 8, limit));
    }
}
