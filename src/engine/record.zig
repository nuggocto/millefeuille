const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Record = @This();
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const magic = "MFRD";
const version = 1;
const seal_payload_size = 72;

pub const header_size = 36;
pub const write_size = header_size + types.block_size;
pub const discard_size = header_size;
pub const seal_size = header_size + seal_payload_size;
pub const Buffer = [write_size]u8;

pub const Kind = enum(u8) {
    write = 1,
    discard = 2,
    seal = 3,

    pub fn size(self: Kind) usize {
        return switch (self) {
            .write => write_size,
            .discard => discard_size,
            .seal => seal_size,
        };
    }
};

pub const Seal = struct {
    segment_id: types.SegmentId,
    record_count: u64,
    first_seq: types.Sequence,
    last_seq: types.Sequence,
    data_end_offset: u64,
    digest: [32]u8,

    fn encode(self: Seal, bytes: *[seal_payload_size]u8) void {
        std.mem.writeInt(u64, bytes[0..8], self.segment_id.value, .little);
        std.mem.writeInt(u64, bytes[8..16], self.record_count, .little);
        std.mem.writeInt(u64, bytes[16..24], self.first_seq.value, .little);
        std.mem.writeInt(u64, bytes[24..32], self.last_seq.value, .little);
        std.mem.writeInt(u64, bytes[32..40], self.data_end_offset, .little);
        @memcpy(bytes[40..72], &self.digest);
    }

    fn decode(bytes: *const [seal_payload_size]u8) Seal {
        return .{
            .segment_id = .{ .value = std.mem.readInt(u64, bytes[0..8], .little) },
            .record_count = std.mem.readInt(u64, bytes[8..16], .little),
            .first_seq = .{ .value = std.mem.readInt(u64, bytes[16..24], .little) },
            .last_seq = .{ .value = std.mem.readInt(u64, bytes[24..32], .little) },
            .data_end_offset = std.mem.readInt(u64, bytes[32..40], .little),
            .digest = bytes[40..72].*,
        };
    }
};

pub const Payload = union(Kind) {
    write: *const types.Block,
    discard: void,
    seal: Seal,
};

sequence: types.Sequence,
block_id: types.BlockId,
payload: Payload,

fn finishHeader(bytes: []u8) void {
    std.mem.writeInt(u32, bytes[32..36], Crc32c.hash(bytes[0..32]), .little);
}

pub fn encode(self: Record, buffer: *Buffer) []const u8 {
    const kind: Kind = self.payload;
    const bytes = buffer[0..kind.size()];
    const payload = bytes[header_size..];
    switch (self.payload) {
        .write => |block| @memcpy(payload, block),
        .discard => {},
        .seal => |footer| footer.encode(payload[0..seal_payload_size]),
    }

    @memcpy(bytes[0..4], magic);
    std.mem.writeInt(u16, bytes[4..6], version, .little);
    bytes[6] = @backingInt(kind);
    bytes[7] = 0;
    std.mem.writeInt(u64, bytes[8..16], self.sequence.value, .little);
    std.mem.writeInt(u64, bytes[16..24], self.block_id.value, .little);
    std.mem.writeInt(u32, bytes[24..28], @intCast(payload.len), .little);
    std.mem.writeInt(u32, bytes[28..32], Crc32c.hash(payload), .little);
    finishHeader(bytes);

    return bytes;
}

pub fn parseHeader(bytes: []const u8) !Kind {
    if (bytes.len < header_size) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..4], magic) or
        std.mem.readInt(u16, bytes[4..6], .little) != version or bytes[7] != 0 or
        std.mem.readInt(u32, bytes[32..36], .little) != Crc32c.hash(bytes[0..32])) return error.Corrupt;

    const kind: Kind = switch (bytes[6]) {
        1 => .write,
        2 => .discard,
        3 => .seal,
        else => return error.Corrupt,
    };

    if (std.mem.readInt(u32, bytes[24..28], .little) != kind.size() - header_size) return error.Corrupt;
    if (kind == .seal and std.mem.readInt(u64, bytes[16..24], .little) != 0) return error.Corrupt;
    if (kind != .seal and std.mem.readInt(u64, bytes[8..16], .little) == 0) return error.Corrupt;

    return kind;
}

pub fn decode(bytes: []const u8) !Record {
    const kind = try parseHeader(bytes);
    return decodeWithKind(bytes, kind);
}

pub fn decodeWithKind(bytes: []const u8, kind: Kind) !Record {
    if (bytes.len < kind.size()) return error.Truncated;
    if (bytes.len != kind.size()) return error.Corrupt;

    const payload = bytes[header_size..];
    if (Crc32c.hash(payload) != std.mem.readInt(u32, bytes[28..32], .little)) return error.Corrupt;

    const sequence: types.Sequence = .{ .value = std.mem.readInt(u64, bytes[8..16], .little) };
    const data: Payload = switch (kind) {
        .write => .{ .write = payload[0..types.block_size] },
        .discard => .discard,
        .seal => blk: {
            const footer = Seal.decode(payload[0..seal_payload_size]);
            if (footer.last_seq.value != sequence.value) return error.Corrupt;
            break :blk .{ .seal = footer };
        },
    };

    return .{
        .sequence = sequence,
        .block_id = .{ .value = std.mem.readInt(u64, bytes[16..24], .little) },
        .payload = data,
    };
}

const sample: types.Block = @splat(0x71);
const examples = [_]Record{
    .{
        .sequence = .{ .value = 4 },
        .block_id = .{ .value = 7 },
        .payload = .{ .write = &sample },
    },
    .{
        .sequence = .{ .value = 5 },
        .block_id = .{ .value = 99 },
        .payload = .discard,
    },
    .{
        .sequence = .{ .value = 5 },
        .block_id = .{ .value = 0 },
        .payload = .{ .seal = .{
            .segment_id = .{ .value = 12 },
            .record_count = 2,
            .first_seq = .{ .value = 4 },
            .last_seq = .{ .value = 5 },
            .data_end_offset = write_size + discard_size,
            .digest = @splat(9),
        } },
    },
};

test "every record kind round trips and rejects every incomplete prefix" {
    for (examples) |record| {
        var buffer: Buffer = undefined;
        const bytes = record.encode(&buffer);
        try testing.expectEqualDeep(record, try decode(bytes));

        for (0..bytes.len) |end| try testing.expectError(error.Truncated, decode(bytes[0..end]));
    }
}

test "checksums detect single bit damage across the header and payload" {
    for (examples) |record| {
        var buffer: Buffer = undefined;
        const bytes = record.encode(&buffer);

        for (0..bytes.len) |index| {
            buffer[index] ^= 1;
            try testing.expectError(error.Corrupt, decode(bytes));
            buffer[index] ^= 1;
        }
    }
}

test "a valid header checksum cannot authorize invalid framing" {
    for (examples) |record| {
        for ([_]usize{ 0, 4, 6, 7, 24 }) |index| {
            var buffer: Buffer = undefined;
            const bytes = record.encode(&buffer);
            buffer[index] ^= 0x80;
            finishHeader(&buffer);
            try testing.expectError(error.Corrupt, decode(bytes));
        }
    }

    var buffer: Buffer = undefined;
    const footer = examples[2].encode(&buffer);
    buffer[16] = 1;
    finishHeader(&buffer);
    try testing.expectError(error.Corrupt, decode(footer));
}
