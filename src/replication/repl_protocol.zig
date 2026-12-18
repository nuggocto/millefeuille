const std = @import("std");
const types = @import("../engine/types.zig");
const VolumeId = types.VolumeId;
const Epoch = types.WriteEpoch;
const Block = types.Block;
const Crc = std.hash.crc.@"CRC-32/ISCSI";

pub const Kind = enum(u8) { write = 1, discard = 2 };
pub const Reason = enum(u8) {
    stale_epoch = 1,
    wrong_volume = 2,
    invalid_sequence = 3,
    resync_mismatch = 4,
    recovery_required = 5,
};

pub const Append = struct {
    volume_id: VolumeId,
    epoch: Epoch,
    seq: u64,
    kind: Kind,
    block_id: types.BlockId,
    data: ?Block,
};

pub const Begin = struct {
    volume_id: VolumeId,
    epoch: Epoch,
    baseline_seq: u64,
    block_count: u64,
    logical_digest: [32]u8,
};

pub const Ack = struct {
    volume_id: VolumeId,
    epoch: Epoch,
    received_seq: u64,
    durable_seq: u64,
};

pub const Gap = struct {
    volume_id: VolumeId,
    epoch: Epoch,
    expected_seq: u64,
    received_seq: u64,
    durable_seq: u64,
    needs_resync: bool,
};

pub const Tag = enum(u8) {
    append = 1,
    flush = 2,
    resync_begin = 3,
    resync_block = 4,
    resync_end = 5,
    ack = 6,
    gap = 7,
    reject = 8,
};

pub const Message = union(Tag) {
    append: Append,
    flush: struct { volume_id: VolumeId, epoch: Epoch, target_seq: u64 },
    resync_begin: Begin,
    resync_block: struct {
        volume_id: VolumeId,
        epoch: Epoch,
        baseline_seq: u64,
        block_id: types.BlockId,
        data: ?Block,
    },
    resync_end: struct {
        volume_id: VolumeId,
        epoch: Epoch,
        baseline_seq: u64,
        logical_digest: [32]u8,
    },
    ack: Ack,
    gap: Gap,
    reject: struct { volume_id: VolumeId, current_epoch: Epoch, reason: Reason },

    pub fn volumeId(self: *const Message) VolumeId {
        return switch (self.*) {
            inline else => |*m| m.volume_id,
        };
    }

    pub fn writeEpoch(self: *const Message) Epoch {
        return switch (self.*) {
            .reject => |m| m.current_epoch,
            inline else => |*m| m.epoch,
        };
    }

    pub fn isRequest(self: *const Message) bool {
        return switch (self.*) {
            .ack, .gap, .reject => false,
            else => true,
        };
    }
};

pub const header_size = 16;
pub const Buffer = [header_size + 41 + types.block_size]u8;

comptime {
    std.debug.assert(header_size == 16);
    std.debug.assert(@sizeOf(Buffer) == 16 + 41 + 4096);
}

fn put(dst: *[8]u8, value: u64) void {
    std.mem.writeInt(u64, dst, value, .little);
}

fn get(src: *const [8]u8) u64 {
    return std.mem.readInt(u64, src, .little);
}

fn checksum(bytes: []const u8) u32 {
    var crc = Crc.init();
    crc.update(bytes[0..12]);
    crc.update(bytes[header_size..]);
    return crc.final();
}

pub fn encode(buffer: *Buffer, message: *const Message) ![]const u8 {
    const tag: Tag = message.*;
    @memcpy(buffer[0..4], "MFRP");
    std.mem.writeInt(u16, buffer[4..6], 1, .little);
    buffer[6] = @backingInt(tag);
    buffer[7] = 0;
    const body = buffer[header_size..];
    @memcpy(body[0..16], &message.volumeId());
    put(body[16..24], message.writeEpoch().value);

    const size: usize = switch (message.*) {
        inline .append, .resync_block => |*m, which| blk: {
            const kind: Kind = if (m.data != null) .write else .discard;
            if (which == .append and m.kind != kind) return error.InvalidFrame;

            put(body[24..32], if (which == .append) m.seq else m.baseline_seq);
            put(body[32..40], m.block_id.value);
            body[40] = @backingInt(kind);
            if (m.data) |*data| @memcpy(body[41..], data);
            break :blk if (m.data == null) 41 else body.len;
        },

        .flush => |m| blk: {
            put(body[24..32], m.target_seq);
            break :blk 32;
        },

        .resync_begin => |m| blk: {
            put(body[24..32], m.baseline_seq);
            put(body[32..40], m.block_count);
            @memcpy(body[40..72], &m.logical_digest);
            break :blk 72;
        },

        .resync_end => |m| blk: {
            put(body[24..32], m.baseline_seq);
            @memcpy(body[32..64], &m.logical_digest);
            break :blk 64;
        },

        .ack => |m| blk: {
            put(body[24..32], m.received_seq);
            put(body[32..40], m.durable_seq);
            break :blk 40;
        },

        .gap => |m| blk: {
            put(body[24..32], m.received_seq);
            put(body[32..40], m.durable_seq);
            put(body[40..48], m.expected_seq);
            body[48] = @intFromBool(m.needs_resync);
            break :blk 49;
        },

        .reject => |m| blk: {
            body[24] = @backingInt(m.reason);
            break :blk 25;
        },
    };

    std.mem.writeInt(u32, buffer[8..12], @intCast(size), .little);
    const frame = buffer[0 .. header_size + size];
    std.mem.writeInt(u32, buffer[12..16], checksum(frame), .little);
    return frame;
}

pub fn frameSize(header: *const [header_size]u8) !usize {
    if (!std.mem.eql(u8, header[0..4], "MFRP")) return error.InvalidFrame;
    if (std.mem.readInt(u16, header[4..6], .little) != 1) return error.InvalidFrame;
    if (header[7] != 0) return error.InvalidFrame;

    const tag = std.enums.fromInt(Tag, header[6]) orelse return error.InvalidFrame;
    const size = std.mem.readInt(u32, header[8..12], .little);
    const valid = switch (tag) {
        .append, .resync_block => size == 41 or size == 41 + types.block_size,
        .flush => size == 32,
        .resync_begin => size == 72,
        .resync_end => size == 64,
        .ack => size == 40,
        .gap => size == 49,
        .reject => size == 25,
    };
    if (!valid) return error.InvalidFrame;
    return header_size + size;
}

pub fn decode(bytes: []const u8) !Message {
    if (bytes.len < header_size) return error.Truncated;

    const size = try frameSize(bytes[0..header_size]);
    if (bytes.len < size) return error.Truncated;
    if (bytes.len != size) return error.InvalidFrame;

    const stored_crc = std.mem.readInt(u32, bytes[12..16], .little);
    if (checksum(bytes) != stored_crc) return error.InvalidFrame;

    const tag: Tag = @fromBackingInt(bytes[6]);
    const body = bytes[header_size..];
    const id = body[0..16].*;
    const epoch: Epoch = .{ .value = get(body[16..24]) };

    switch (tag) {
        .append, .resync_block => {
            const kind = std.enums.fromInt(Kind, body[40]) orelse return error.InvalidFrame;
            if ((body.len > 41) != (kind == .write)) return error.InvalidFrame;

            const data: ?Block = if (kind == .write) body[41..][0..types.block_size].* else null;
            const seq = get(body[24..32]);
            const block: types.BlockId = .{ .value = get(body[32..40]) };

            if (tag == .append) return .{ .append = .{
                .volume_id = id,
                .epoch = epoch,
                .seq = seq,
                .block_id = block,
                .kind = kind,
                .data = data,
            } };

            return .{ .resync_block = .{
                .volume_id = id,
                .epoch = epoch,
                .baseline_seq = seq,
                .block_id = block,
                .data = data,
            } };
        },

        .flush => return .{ .flush = .{ .volume_id = id, .epoch = epoch, .target_seq = get(body[24..32]) } },

        .resync_begin => return .{ .resync_begin = .{
            .volume_id = id,
            .epoch = epoch,
            .baseline_seq = get(body[24..32]),
            .block_count = get(body[32..40]),
            .logical_digest = body[40..72].*,
        } },

        .resync_end => return .{ .resync_end = .{
            .volume_id = id,
            .epoch = epoch,
            .baseline_seq = get(body[24..32]),
            .logical_digest = body[32..64].*,
        } },

        .ack, .gap => {
            const received = get(body[24..32]);
            const durable = get(body[32..40]);
            if (durable > received) return error.InvalidFrame;

            if (tag == .ack) return .{ .ack = .{
                .volume_id = id,
                .epoch = epoch,
                .received_seq = received,
                .durable_seq = durable,
            } };

            if (body[48] > 1 or get(body[40..48]) != received +| 1) return error.InvalidFrame;
            return .{ .gap = .{
                .volume_id = id,
                .epoch = epoch,
                .received_seq = received,
                .durable_seq = durable,
                .expected_seq = received +| 1,
                .needs_resync = body[48] == 1,
            } };
        },

        .reject => return .{ .reject = .{
            .volume_id = id,
            .current_epoch = epoch,
            .reason = std.enums.fromInt(Reason, body[24]) orelse return error.InvalidFrame,
        } },
    }
}

test "replication frames round trip and detect damage to headers lengths and payloads" {
    const testing = std.testing;
    const id: VolumeId = @splat(21);
    const epoch: Epoch = .{ .value = 763 };
    const data: Block = @splat(47);
    const block: types.BlockId = .{ .value = 3 };
    const digest: [32]u8 = @splat(41);
    const requests = [_]Message{
        .{ .append = .{ .volume_id = id, .epoch = epoch, .seq = 8, .kind = .write, .block_id = block, .data = data } },
        .{ .append = .{ .volume_id = id, .epoch = epoch, .seq = 9, .kind = .discard, .block_id = block, .data = null } },
        .{ .flush = .{ .volume_id = id, .epoch = epoch, .target_seq = 9 } },
        .{ .resync_begin = .{ .volume_id = id, .epoch = epoch, .baseline_seq = 11, .block_count = 64, .logical_digest = digest } },
        .{ .resync_block = .{ .volume_id = id, .epoch = epoch, .baseline_seq = 11, .block_id = block, .data = data } },
        .{ .resync_block = .{ .volume_id = id, .epoch = epoch, .baseline_seq = 11, .block_id = block, .data = null } },
        .{ .resync_end = .{ .volume_id = id, .epoch = epoch, .baseline_seq = 11, .logical_digest = digest } },
        .{ .ack = .{ .volume_id = id, .epoch = epoch, .received_seq = 9, .durable_seq = 8 } },
        .{ .gap = .{ .volume_id = id, .epoch = epoch, .expected_seq = 1, .received_seq = 0, .durable_seq = 0, .needs_resync = true } },
        .{ .reject = .{ .volume_id = id, .current_epoch = epoch, .reason = .stale_epoch } },
    };

    var buffer: Buffer = undefined;
    for (&requests) |*request| {
        const bytes = try encode(&buffer, request);
        try testing.expectEqualDeep(request.*, try decode(bytes));
        try testing.expectEqualSlices(u8, &.{ 0xfb, 2 }, bytes[32..34]);
        for (0..bytes.len) |end| try testing.expectError(error.Truncated, decode(bytes[0..end]));
        for ([_]usize{ 0, 4, 6, 7, 8, 12, 16, bytes.len - 1 }) |index| {
            buffer[index] ^= 0x80;
            try testing.expectError(error.InvalidFrame, decode(bytes));
            buffer[index] ^= 0x80;
        }
    }
    const bytes = try encode(&buffer, &requests[0]);
    buffer[header_size + 40] = @backingInt(Kind.discard);
    std.mem.writeInt(u32, buffer[12..16], checksum(bytes), .little);
    try testing.expectError(error.InvalidFrame, decode(bytes));
    std.mem.writeInt(u32, buffer[8..12], std.math.maxInt(u32), .little);
    try testing.expectError(error.InvalidFrame, frameSize(buffer[0..header_size]));
}
