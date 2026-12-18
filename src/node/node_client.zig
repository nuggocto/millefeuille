const types = @import("../engine/types.zig");
const Protocol = @import("protocol.zig");
const Socket = @import("unix_socket.zig");
const Client = @This();

fd: ?Socket.File,
next_id: u64 = 1,
timeout_ns: ?u64 = null,

pub fn connect(path: []const u8) !Client {
    return .{ .fd = try Socket.connect(path) };
}

pub fn connectBounded(path: []const u8, timeout_ns: u64) !Client {
    return .{ .fd = try Socket.connectNonblocking(path), .timeout_ns = timeout_ns };
}

pub fn close(self: *Client) void {
    if (self.fd) |fd| Socket.close(fd);
    self.fd = null;
}

fn exchange(self: *Client, operation: Protocol.Operation, timeout_ns: ?u64) !Protocol.Response {
    const fd = self.fd orelse return error.ConnectionClosed;
    errdefer self.close();

    const id = self.next_id;
    self.next_id +%= 1;
    var buffer: Protocol.Buffer = undefined;
    const deadline = if (timeout_ns) |ns| try Socket.now() +| ns else null;
    const request: Protocol.Request = .{ .request_id = id, .operation = operation };
    try Socket.sendAll(fd, Protocol.encodeRequest(&buffer, &request), .{ .deadline = deadline });

    const bytes = try Socket.receiveFrameDeadline(fd, &buffer, .{ .response = operation }, deadline);
    const response = try Protocol.decodeResponse(bytes, operation);
    if (response.request_id != id) return error.InvalidFrame;
    return response;
}

pub fn call(self: *Client, operation: Protocol.Operation, timeout_ns: ?u64) !Protocol.Result {
    const response = try self.exchange(operation, timeout_ns);
    try response.code.check();
    return response.result;
}

pub fn read(self: *Client, block: types.BlockId, out: *types.Block) !void {
    const result = try self.call(.{ .read = .{ .block_id = block } }, self.timeout_ns);
    out.* = result.block;
}

pub fn readSnapshot(self: *Client, id: types.SnapshotId, block: types.BlockId, out: *types.Block) !void {
    if (id.value == 0) return error.SnapshotNotFound;
    const result = try self.call(.{ .read = .{ .block_id = block, .snapshot_id = id } }, self.timeout_ns);
    out.* = result.block;
}

pub fn write(self: *Client, block: types.BlockId, data: *const types.Block) !types.Sequence {
    return (try self.call(.{ .write = .{ .block_id = block, .data = data.* } }, self.timeout_ns)).sequence;
}

pub fn fuaWrite(self: *Client, block: types.BlockId, data: *const types.Block) !types.Sequence {
    return (try self.call(.{ .fua_write = .{ .block_id = block, .data = data.* } }, self.timeout_ns)).sequence;
}

pub fn flush(self: *Client) !types.Sequence {
    return (try self.call(.flush, self.timeout_ns)).sequence;
}

pub fn discard(self: *Client, block: types.BlockId) !types.Sequence {
    return (try self.call(.{ .discard = block }, self.timeout_ns)).sequence;
}

pub fn createSnapshot(self: *Client) !types.SnapshotId {
    return (try self.call(.create_snapshot, self.timeout_ns)).snapshot_id;
}

pub fn deleteSnapshot(self: *Client, id: types.SnapshotId) !void {
    _ = try self.call(.{ .delete_snapshot = id }, self.timeout_ns);
}

pub fn listSnapshots(self: *Client) !Protocol.SnapshotList {
    return (try self.call(.list_snapshots, self.timeout_ns)).snapshots;
}

pub fn status(self: *Client) !Protocol.Status {
    return (try self.call(.status, self.timeout_ns)).status;
}

pub fn shutdown(self: *Client) !void {
    _ = try self.call(.shutdown, self.timeout_ns);
    self.close();
}
