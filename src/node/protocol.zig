const std = @import("std");
const testing = std.testing;
const types = @import("../engine/types.zig");
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const version = 1;
pub const header_size = 28;
pub const max_payload = 8 + types.block_size;
pub const Header = [header_size]u8;
pub const Buffer = [header_size + max_payload]u8;

comptime {
    std.debug.assert(header_size == 28);
    std.debug.assert(max_payload == 8 + 4096);
    std.debug.assert(Status.size == 128);
}

pub const Op = enum(u8) {
    read = 1,
    write = 2,
    fua_write = 3,
    flush = 4,
    discard = 5,
    create_snapshot = 6,
    delete_snapshot = 7,
    list_snapshots = 8,
    status = 9,
    shutdown = 10,

    fn size(self: Op) usize {
        return switch (self) {
            .read => 16,
            .write, .fua_write => max_payload,
            .discard, .delete_snapshot => 8,
            .flush, .create_snapshot, .list_snapshots, .status, .shutdown => 0,
        };
    }
};

pub const Code = enum(u8) {
    ok = 0,
    out_of_bounds = 1,
    no_space_left = 2,
    corrupt = 3,
    recovery_required = 4,
    snapshot_not_found = 5,
    too_many_snapshots = 6,
    invalid_request = 7,
    shutting_down = 8,
    queue_full = 9,
    io_error = 10,

    pub fn fromError(err: anyerror) Code {
        return switch (err) {
            error.OutOfBounds => .out_of_bounds,
            error.NoSpaceLeft => .no_space_left,
            error.Corrupt => .corrupt,
            error.RecoveryRequired => .recovery_required,
            error.SnapshotNotFound => .snapshot_not_found,
            error.TooManySnapshots => .too_many_snapshots,
            error.InvalidRequest => .invalid_request,
            error.ShuttingDown => .shutting_down,
            error.QueueFull => .queue_full,
            else => .io_error,
        };
    }

    pub fn check(self: Code) !void {
        return switch (self) {
            .ok => {},
            .out_of_bounds => error.OutOfBounds,
            .no_space_left => error.NoSpaceLeft,
            .corrupt => error.Corrupt,
            .recovery_required => error.RecoveryRequired,
            .snapshot_not_found => error.SnapshotNotFound,
            .too_many_snapshots => error.TooManySnapshots,
            .invalid_request => error.InvalidRequest,
            .shutting_down => error.ShuttingDown,
            .queue_full => error.QueueFull,
            .io_error => error.IoError,
        };
    }
};

pub const Write = struct {
    block_id: types.BlockId,
    data: types.Block,
};

pub const Operation = union(Op) {
    read: struct {
        block_id: types.BlockId,
        snapshot_id: types.SnapshotId = .{ .value = 0 },
    },
    write: Write,
    fua_write: Write,
    flush,
    discard: types.BlockId,
    create_snapshot,
    delete_snapshot: types.SnapshotId,
    list_snapshots,
    status,
    shutdown,
};

pub const Request = struct {
    request_id: u64,
    operation: Operation,
};

pub const SnapshotList = struct {
    count: u32 = 0,
    ids: [types.max_snapshots]types.SnapshotId = @splat(.{ .value = 0 }),

    pub fn items(self: *const SnapshotList) []const types.SnapshotId {
        return self.ids[0..self.count];
    }
};

pub const Pressure = enum(u8) { normal = 0, low_space = 1, hard_refusal = 2 };

pub const Status = struct {
    block_count: u64,
    accepted_seq: u64,
    os_written_seq: u64,
    durable_seq: u64,
    snapshot_count: u32,
    used_bytes: u64,
    capacity_bytes: u64,
    reserve_bytes: u64,
    pressure: Pressure,
    healthy: bool,
    in_flight: u32,
    shutting_down: bool,

    write_epoch: u64,
    checkpoint_id: u64,
    checkpoint_seq: u64,
    first_segment_id: u64,
    last_segment_id: u64,

    compaction_active: bool,
    compaction_source_segment: u64,
    compaction_cursor: u32,
    compaction_candidates: u32,
    read_pins: u32,

    const size = 128;

    fn encode(self: Status, out: *[size]u8) void {
        put64(out[0..8], self.block_count);
        put64(out[8..16], self.accepted_seq);
        put64(out[16..24], self.os_written_seq);
        put64(out[24..32], self.durable_seq);
        put32(out[32..36], self.snapshot_count);
        put64(out[36..44], self.used_bytes);
        put64(out[44..52], self.capacity_bytes);
        put64(out[52..60], self.reserve_bytes);
        out[60] = @backingInt(self.pressure);
        out[61] = @intFromBool(self.healthy);
        put32(out[62..66], self.in_flight);
        out[66] = @intFromBool(self.shutting_down);

        put64(out[67..75], self.write_epoch);
        put64(out[75..83], self.checkpoint_id);
        put64(out[83..91], self.checkpoint_seq);
        put64(out[91..99], self.first_segment_id);
        put64(out[99..107], self.last_segment_id);

        out[107] = @intFromBool(self.compaction_active);
        put64(out[108..116], self.compaction_source_segment);
        put32(out[116..120], self.compaction_cursor);
        put32(out[120..124], self.compaction_candidates);
        put32(out[124..128], self.read_pins);
    }

    fn decode(bytes: *const [size]u8) !Status {
        if (bytes[61] > 1 or bytes[66] > 1 or bytes[107] > 1) return error.InvalidFrame;
        const result: Status = .{
            .block_count = get64(bytes[0..8]),
            .accepted_seq = get64(bytes[8..16]),
            .os_written_seq = get64(bytes[16..24]),
            .durable_seq = get64(bytes[24..32]),
            .snapshot_count = get32(bytes[32..36]),
            .used_bytes = get64(bytes[36..44]),
            .capacity_bytes = get64(bytes[44..52]),
            .reserve_bytes = get64(bytes[52..60]),
            .pressure = std.enums.fromInt(Pressure, bytes[60]) orelse return error.InvalidFrame,
            .healthy = bytes[61] == 1,
            .in_flight = get32(bytes[62..66]),
            .shutting_down = bytes[66] == 1,

            .write_epoch = get64(bytes[67..75]),
            .checkpoint_id = get64(bytes[75..83]),
            .checkpoint_seq = get64(bytes[83..91]),
            .first_segment_id = get64(bytes[91..99]),
            .last_segment_id = get64(bytes[99..107]),

            .compaction_active = bytes[107] == 1,
            .compaction_source_segment = get64(bytes[108..116]),
            .compaction_cursor = get32(bytes[116..120]),
            .compaction_candidates = get32(bytes[120..124]),
            .read_pins = get32(bytes[124..128]),
        };

        if (result.snapshot_count > types.max_snapshots) return error.InvalidFrame;
        if (result.durable_seq > result.os_written_seq) return error.InvalidFrame;
        if (result.os_written_seq > result.accepted_seq) return error.InvalidFrame;
        if (result.checkpoint_seq > result.durable_seq) return error.InvalidFrame;
        if (result.checkpoint_id == 0 and result.checkpoint_seq != 0) return error.InvalidFrame;

        if (result.block_count == 0) return error.InvalidFrame;
        if (result.block_count > std.math.maxInt(u64) / types.block_size) {
            return error.InvalidFrame;
        }
        if (result.first_segment_id > result.last_segment_id or result.last_segment_id == 0) {
            return error.InvalidFrame;
        }

        if (result.compaction_cursor > result.compaction_candidates) return error.InvalidFrame;
        if (result.compaction_candidates > result.block_count) return error.InvalidFrame;
        if (result.compaction_active) {
            if (result.compaction_source_segment == 0) return error.InvalidFrame;
            if (result.compaction_source_segment >= result.last_segment_id) {
                return error.InvalidFrame;
            }
            if (result.compaction_candidates == 0) return error.InvalidFrame;
        } else if (result.compaction_source_segment != 0 or result.compaction_candidates != 0) {
            return error.InvalidFrame;
        }

        return result;
    }
};

pub const Result = union(enum) {
    empty,
    block: types.Block,
    sequence: types.Sequence,
    snapshot_id: types.SnapshotId,
    snapshots: SnapshotList,
    status: Status,
};

pub const Response = struct {
    request_id: u64,
    code: Code = .ok,
    result: Result = .empty,
};

fn put32(bytes: *[4]u8, value: u32) void {
    std.mem.writeInt(u32, bytes, value, .little);
}

fn put64(bytes: *[8]u8, value: u64) void {
    std.mem.writeInt(u64, bytes, value, .little);
}

fn get32(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}

fn get64(bytes: *const [8]u8) u64 {
    return std.mem.readInt(u64, bytes, .little);
}

fn frame(buffer: *Buffer, tag: u8, id: u64, size: usize) []const u8 {
    const end = header_size + size;
    @memcpy(buffer[0..4], "MFND");
    std.mem.writeInt(u16, buffer[4..6], version, .little);
    buffer[6] = tag;
    buffer[7] = 0;
    put64(buffer[8..16], id);
    put32(buffer[16..20], @intCast(size));
    put32(buffer[20..24], Crc32c.hash(buffer[header_size..end]));
    put32(buffer[24..28], Crc32c.hash(buffer[0..24]));
    return buffer[0..end];
}

pub fn encodeRequest(buffer: *Buffer, request: *const Request) []const u8 {
    const bytes = buffer[header_size..];
    const op: Op = request.operation;
    switch (request.operation) {
        .read => |read| {
            put64(bytes[0..8], read.block_id.value);
            put64(bytes[8..16], read.snapshot_id.value);
        },
        .write, .fua_write => |*write| {
            put64(bytes[0..8], write.block_id.value);
            @memcpy(bytes[8..], &write.data);
        },
        .discard => |id| put64(bytes[0..8], id.value),
        .delete_snapshot => |id| put64(bytes[0..8], id.value),
        .flush, .create_snapshot, .list_snapshots, .status, .shutdown => {},
    }
    return frame(buffer, @backingInt(op), request.request_id, op.size());
}

pub fn encodeResponse(buffer: *Buffer, response: *const Response) []const u8 {
    const bytes = buffer[header_size..];
    const size: usize = switch (response.result) {
        .empty => 0,
        .block => |*block| blk: {
            @memcpy(bytes[0..types.block_size], block);
            break :blk types.block_size;
        },
        .sequence => |sequence| blk: {
            put64(bytes[0..8], sequence.value);
            break :blk 8;
        },
        .snapshot_id => |id| blk: {
            put64(bytes[0..8], id.value);
            break :blk 8;
        },
        .snapshots => |*list| blk: {
            put32(bytes[0..4], list.count);
            for (list.items(), 0..) |id, i| put64(bytes[4 + i * 8 ..][0..8], id.value);
            break :blk 4 + list.count * 8;
        },
        .status => |status| blk: {
            status.encode(bytes[0..Status.size]);
            break :blk Status.size;
        },
    };
    return frame(buffer, @backingInt(response.code), response.request_id, size);
}

pub const Direction = union(enum) {
    request,
    response: Op,
};

pub fn frameSize(header: *const Header, direction: Direction) !usize {
    if (!std.mem.eql(u8, header[0..4], "MFND") or std.mem.readInt(u16, header[4..6], .little) != version or
        header[7] != 0 or get32(header[24..28]) != Crc32c.hash(header[0..24])) return error.InvalidFrame;

    const size = get32(header[16..20]);
    if (size > max_payload) return error.InvalidFrame;
    switch (direction) {
        .request => {
            const op = std.enums.fromInt(Op, header[6]) orelse return error.InvalidFrame;
            if (size != op.size()) return error.InvalidFrame;
        },
        .response => |op| {
            const code = std.enums.fromInt(Code, header[6]) orelse return error.InvalidFrame;
            const valid = if (code != .ok) size == 0 else switch (op) {
                .read => size == types.block_size,
                .write, .fua_write, .flush, .discard, .create_snapshot => size == 8,
                .delete_snapshot, .shutdown => size == 0,
                .list_snapshots => size >= 4 and size <= 4 + 8 * types.max_snapshots and (size - 4) % 8 == 0,
                .status => size == Status.size,
            };
            if (!valid) return error.InvalidFrame;
        },
    }
    return header_size + size;
}

fn payload(bytes: []const u8, direction: Direction) ![]const u8 {
    if (bytes.len < header_size) return error.Truncated;
    const size = try frameSize(bytes[0..header_size], direction);
    if (bytes.len < size) return error.Truncated;
    if (bytes.len != size or get32(bytes[20..24]) != Crc32c.hash(bytes[header_size..])) return error.InvalidFrame;
    return bytes[header_size..];
}

pub fn decodeRequest(bytes: []const u8) !Request {
    const data = try payload(bytes, .request);
    const op: Op = @fromBackingInt(bytes[6]);

    const operation: Operation = switch (op) {
        .read => .{ .read = .{
            .block_id = .{ .value = get64(data[0..8]) },
            .snapshot_id = .{ .value = get64(data[8..16]) },
        } },

        .write, .fua_write => blk: {
            const write: Write = .{
                .block_id = .{ .value = get64(data[0..8]) },
                .data = data[8..][0..types.block_size].*,
            };
            break :blk if (op == .write) .{ .write = write } else .{ .fua_write = write };
        },

        .flush => .flush,
        .discard => .{ .discard = .{ .value = get64(data[0..8]) } },
        .create_snapshot => .create_snapshot,
        .delete_snapshot => .{ .delete_snapshot = .{ .value = get64(data[0..8]) } },
        .list_snapshots => .list_snapshots,
        .status => .status,
        .shutdown => .shutdown,
    };

    return .{ .request_id = get64(bytes[8..16]), .operation = operation };
}

pub fn decodeResponse(bytes: []const u8, op: Op) !Response {
    const data = try payload(bytes, .{ .response = op });
    const code: Code = @fromBackingInt(bytes[6]);
    const id = get64(bytes[8..16]);
    if (code != .ok) return .{ .request_id = id, .code = code };

    const result: Result = switch (op) {
        .read => .{ .block = data[0..types.block_size].* },
        .write, .fua_write, .flush, .discard => .{ .sequence = .{ .value = get64(data[0..8]) } },

        .create_snapshot => blk: {
            const value = get64(data[0..8]);
            if (value == 0) return error.InvalidFrame;
            break :blk .{ .snapshot_id = .{ .value = value } };
        },

        .delete_snapshot, .shutdown => .empty,

        .list_snapshots => blk: {
            var list: SnapshotList = .{ .count = get32(data[0..4]) };
            if (list.count != (data.len - 4) / 8) return error.InvalidFrame;

            var previous: u64 = 0;
            for (list.ids[0..list.count], 0..) |*item, i| {
                item.value = get64(data[4 + i * 8 ..][0..8]);
                if (item.value <= previous) return error.InvalidFrame;
                previous = item.value;
            }
            break :blk .{ .snapshots = list };
        },

        .status => .{ .status = try Status.decode(data[0..Status.size]) },
    };

    return .{ .request_id = id, .result = result };
}

test "every operation and success payload round trips with exact request identity" {
    const id: u64 = 0x0102030405060708;
    const write: Write = .{ .block_id = .{ .value = 78 }, .data = @splat(0xb1) };
    const sequence: Result = .{ .sequence = .{ .value = 1234 } };
    var list: SnapshotList = .{ .count = 2 };
    list.ids[0].value = 9;
    list.ids[1].value = 31;
    const status: Status = .{
        .block_count = 512,
        .accepted_seq = 7,
        .os_written_seq = 6,
        .durable_seq = 5,
        .snapshot_count = 2,
        .used_bytes = 41,
        .capacity_bytes = 50,
        .reserve_bytes = 7,
        .pressure = .low_space,
        .healthy = true,
        .in_flight = 3,
        .shutting_down = false,

        .write_epoch = 14,
        .checkpoint_id = 2,
        .checkpoint_seq = 4,
        .first_segment_id = 3,
        .last_segment_id = 5,

        .compaction_active = true,
        .compaction_source_segment = 1,
        .compaction_cursor = 6,
        .compaction_candidates = 17,
        .read_pins = 8,
    };

    const Case = struct { Operation, Result };
    for ([_]Case{
        .{ .{ .read = .{ .block_id = write.block_id, .snapshot_id = .{ .value = 9 } } }, .{ .block = write.data } },
        .{ .{ .write = write }, sequence },
        .{ .{ .fua_write = write }, sequence },
        .{ .flush, sequence },
        .{ .{ .discard = write.block_id }, sequence },
        .{ .create_snapshot, .{ .snapshot_id = list.ids[1] } },
        .{ .{ .delete_snapshot = list.ids[0] }, .empty },
        .{ .list_snapshots, .{ .snapshots = list } },
        .{ .status, .{ .status = status } },
        .{ .shutdown, .empty },
    }) |case| {
        var buffer: Buffer = undefined;
        const request: Request = .{ .request_id = id, .operation = case[0] };
        const bytes = encodeRequest(&buffer, &request);
        try testing.expectEqualSlices(u8, &.{ 8, 7, 6, 5, 4, 3, 2, 1 }, bytes[8..16]);
        try testing.expectEqualDeep(request, try decodeRequest(bytes));

        const response: Response = .{ .request_id = id, .result = case[1] };
        try testing.expectEqualDeep(response, try decodeResponse(encodeResponse(&buffer, &response), case[0]));
    }

    for (1..11) |value| {
        const code: Code = @fromBackingInt(@intCast(value));
        var buffer: Buffer = undefined;
        const response: Response = .{ .request_id = id, .code = code };
        try testing.expectEqualDeep(response, try decodeResponse(encodeResponse(&buffer, &response), .read));
        if (code.check()) {
            return error.ExpectedFailureStatus;
        } else |err| {
            try testing.expectEqual(code, Code.fromError(err));
        }
    }
}

test "checksums and exact frame lengths protect requests and responses" {
    var buffer: Buffer = undefined;
    const write: Write = .{ .block_id = .{ .value = 1 }, .data = @splat(7) };
    const request = encodeRequest(&buffer, &.{ .request_id = 9, .operation = .{ .write = write } });
    for (0..request.len) |end| try testing.expectError(error.Truncated, decodeRequest(request[0..end]));
    for ([_]usize{ 0, 4, 6, 7, 8, 16, 20, 24, 28, 36, request.len - 1 }) |index| {
        buffer[index] ^= 1;
        try testing.expectError(error.InvalidFrame, decodeRequest(request));
        buffer[index] ^= 1;
    }

    const reply = encodeResponse(&buffer, &.{ .request_id = 22, .result = .{ .block = write.data } });
    for (0..reply.len) |end| try testing.expectError(error.Truncated, decodeResponse(reply[0..end], .read));
    buffer[reply.len - 1] ^= 1;
    try testing.expectError(error.InvalidFrame, decodeResponse(reply, .read));
    buffer[reply.len - 1] ^= 1;
    try testing.expectError(error.InvalidFrame, decodeResponse(reply, .flush));
    try testing.expectError(error.InvalidFrame, decodeResponse(buffer[0 .. reply.len + 1], .read));
}

test "valid checksums cannot authorize unknown fields, oversized lengths or malformed snapshot lists" {
    var buffer: Buffer = undefined;
    for ([_]usize{ 0, 4, 6, 7 }) |index| {
        const bytes = encodeRequest(&buffer, &.{ .request_id = 1, .operation = .flush });
        buffer[index] = 0xfe;
        put32(buffer[24..28], Crc32c.hash(buffer[0..24]));
        try testing.expectError(error.InvalidFrame, decodeRequest(bytes));
        try testing.expectError(error.InvalidFrame, decodeResponse(bytes, .shutdown));
    }
    for ([_]u32{ 1, max_payload + 1, std.math.maxInt(u32) }) |size| {
        const bytes = encodeRequest(&buffer, &.{ .request_id = 9, .operation = .flush });
        put32(buffer[16..20], size);
        put32(buffer[24..28], Crc32c.hash(buffer[0..24]));
        try testing.expectError(error.InvalidFrame, decodeRequest(bytes));
        try testing.expectError(error.InvalidFrame, decodeResponse(bytes, .flush));
    }

    var list: SnapshotList = .{ .count = 2 };
    list.ids[0].value = 8;
    list.ids[1].value = 8;
    const bytes = encodeResponse(&buffer, &.{ .request_id = 0, .result = .{ .snapshots = list } });
    try testing.expectError(error.InvalidFrame, decodeResponse(bytes, .list_snapshots));
    put32(buffer[header_size..][0..4], std.math.maxInt(u32));
    try testing.expectError(error.InvalidFrame, decodeResponse(frame(&buffer, 0, 0, 20), .list_snapshots));
}

test "status rejects inconsistent checkpoint, segment and compaction fields" {
    var bytes: [Status.size]u8 = @splat(0);
    put64(bytes[0..8], 8);
    put64(bytes[91..99], 2);
    put64(bytes[99..107], 2);
    _ = try Status.decode(&bytes);

    put64(bytes[83..91], 1);
    try testing.expectError(error.InvalidFrame, Status.decode(&bytes));
    put64(bytes[83..91], 0);
    put64(bytes[91..99], 3);
    try testing.expectError(error.InvalidFrame, Status.decode(&bytes));
    put64(bytes[91..99], 2);

    put64(bytes[108..116], 1);
    try testing.expectError(error.InvalidFrame, Status.decode(&bytes));
    bytes[107] = 1;
    put32(bytes[120..124], 2);
    put32(bytes[116..120], 3);
    try testing.expectError(error.InvalidFrame, Status.decode(&bytes));
    put32(bytes[116..120], 2);
    _ = try Status.decode(&bytes);
    bytes[107] = 2;
    try testing.expectError(error.InvalidFrame, Status.decode(&bytes));
}
