const std = @import("std");
const linux = std.os.linux;
const types = @import("../engine/types.zig");
const Protocol = @import("protocol.zig");
const Node = @import("node.zig");
const Socket = @import("unix_socket.zig");
const Nbd = @This();

pub const TestClient = @import("nbd_test.zig").Client;

pub const Config = struct {
    socket_path: []const u8,
    export_name: []const u8 = "",
    max_connections: u16 = 8,
};

pub const max_block = 64 * types.block_size;
const max_option = 4096;
const transmission_flags = 0x002d;
const fua: u16 = 1;

const Option = enum(u32) { export_name = 1, abort = 2, list = 3, info = 6, go = 7, _ };
const Reply = enum(u32) {
    ack = 1,
    server = 2,
    info = 3,
    unsupported = 0x80000001,
    invalid = 0x80000003,
    unknown = 0x80000006,
};
const Command = enum(u16) { read = 0, write = 1, disc = 2, flush = 3, trim = 4, _ };

allocator: std.mem.Allocator,
node: *Node,
name: []const u8,
size: u64,
listener: Socket.Listener,
workers: []Worker,
stop_fd: Socket.File,

mutex: std.Io.Mutex = .init,
join_mutex: std.Io.Mutex = .init,
stopping: std.Io.Event = .unset,
joined: bool = false,

pub fn init(allocator: std.mem.Allocator, node: *Node, config: Config) !*Nbd {
    if (config.max_connections == 0 or config.export_name.len > max_option - 6 or
        std.mem.findScalar(u8, config.export_name, 0) != null or
        !std.unicode.utf8ValidateSlice(config.export_name)) return error.InvalidConfig;

    const status = (try node.submit(.status, null)).status;
    const self = try allocator.create(Nbd);
    errdefer allocator.destroy(self);
    const name = try allocator.dupe(u8, config.export_name);
    errdefer allocator.free(name);
    const workers = try allocator.alloc(Worker, config.max_connections);
    errdefer allocator.free(workers);
    for (workers) |*worker| worker.* = .{ .server = self };

    const rc = linux.eventfd(0, linux.EFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.EventFailed;
    const stop_fd: Socket.File = @intCast(rc);
    errdefer Socket.close(stop_fd);

    self.* = .{
        .allocator = allocator,
        .node = node,
        .name = name,
        .size = status.block_count * types.block_size,
        .listener = try Socket.Listener.listen(config.socket_path, config.max_connections),
        .workers = workers,
        .stop_fd = stop_fd,
    };
    errdefer self.shutdown() catch {};

    for (workers) |*worker| worker.thread = try std.Thread.spawn(.{}, Worker.run, .{worker});
    return self;
}

pub fn initiateShutdown(self: *Nbd) void {
    const io = self.node.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.stopping.isSet()) return;

    self.stopping.set(io);
    Socket.stopReading(self.listener.fd);
    for (self.workers) |*worker| {
        if (worker.fd) |fd| Socket.stopReading(fd);
    }

    const one: u64 = 1;
    while (linux.errno(linux.write(self.stop_fd, std.mem.asBytes(&one), 8)) == .INTR) {}
}

pub fn shutdown(self: *Nbd) !void {
    const io = self.node.io;
    self.join_mutex.lockUncancelable(io);
    defer self.join_mutex.unlock(io);
    if (self.joined) return;

    self.initiateShutdown();
    for (self.workers) |*worker| {
        if (worker.thread) |thread| thread.join();
    }
    self.joined = true;
    try self.listener.deinit();
}

pub fn deinit(self: *Nbd) !void {
    defer self.allocator.destroy(self);
    defer self.allocator.free(self.name);
    defer self.allocator.free(self.workers);
    defer Socket.close(self.stop_fd);
    try self.shutdown();
}

const Worker = struct {
    server: *Nbd,
    thread: ?std.Thread = null,
    fd: ?Socket.File = null,
    data: [max_block]u8 = undefined,

    fn run(self: *Worker) void {
        const server = self.server;
        const io = server.node.io;

        while (!server.stopping.isSet()) {
            const fd = server.listener.accept() catch {
                if (!server.stopping.isSet()) server.node.initiateShutdown();
                return;
            };
            server.mutex.lockUncancelable(io);
            if (server.stopping.isSet()) {
                server.mutex.unlock(io);
                Socket.close(fd);
                return;
            }
            self.fd = fd;
            server.mutex.unlock(io);

            self.serve(fd) catch {};
            server.mutex.lockUncancelable(io);
            self.fd = null;
            Socket.close(fd);
            server.mutex.unlock(io);
        }
    }

    fn send(self: *Worker, fd: Socket.File, bytes: []const u8) !void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rc = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.ConnectionClosed;
                    sent += rc;
                },
                .INTR => continue,
                .AGAIN => {
                    var fds = [_]linux.pollfd{
                        .{ .fd = fd, .events = linux.POLL.OUT },
                        .{ .fd = self.server.stop_fd, .events = linux.POLL.IN },
                    };
                    const result = linux.poll(&fds, fds.len, -1);
                    if (linux.errno(result) == .INTR) continue;
                    if (linux.errno(result) != .SUCCESS or fds[1].revents != 0) return error.ConnectionClosed;
                },
                else => return error.ConnectionClosed,
            }
        }
    }

    fn reply(self: *Worker, fd: Socket.File, option: Option, code: Reply, payload: []const u8) !void {
        var header: [20]u8 = undefined;
        std.mem.writeInt(u64, header[0..8], 0x0003e889045565a9, .big);
        std.mem.writeInt(u32, header[8..12], @backingInt(option), .big);
        std.mem.writeInt(u32, header[12..16], @backingInt(code), .big);
        std.mem.writeInt(u32, header[16..20], @intCast(payload.len), .big);
        try self.send(fd, &header);
        try self.send(fd, payload);
    }

    fn exportInfo(self: *Worker, out: *[10]u8) void {
        std.mem.writeInt(u64, out[0..8], self.server.size, .big);
        std.mem.writeInt(u16, out[8..10], transmission_flags, .big);
    }

    fn info(self: *Worker, fd: Socket.File, option: Option, data: []const u8) !bool {
        const name = self.server.name;
        const parsed = parseInfo(data) catch {
            try self.reply(fd, option, .invalid, "");
            return false;
        };
        if (!std.mem.eql(u8, name, parsed.name)) {
            try self.reply(fd, option, .unknown, "");
            return false;
        }

        var buf: [max_option]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], 0, .big);
        self.exportInfo(buf[2..12]);
        try self.reply(fd, option, .info, buf[0..12]);

        std.mem.writeInt(u16, buf[0..2], 3, .big);
        std.mem.writeInt(u32, buf[2..6], types.block_size, .big);
        std.mem.writeInt(u32, buf[6..10], types.block_size, .big);
        std.mem.writeInt(u32, buf[10..14], max_block, .big);
        try self.reply(fd, option, .info, buf[0..14]);

        if (parsed.want_name) {
            std.mem.writeInt(u16, buf[0..2], 1, .big);
            @memcpy(buf[2..][0..name.len], name);
            try self.reply(fd, option, .info, buf[0 .. 2 + name.len]);
        }
        try self.reply(fd, option, .ack, "");
        return option == .go;
    }

    fn negotiate(self: *Worker, fd: Socket.File) !bool {
        try self.send(fd, "NBDMAGICIHAVEOPT\x00\x03");
        var flags: [4]u8 = undefined;
        try Socket.readExact(fd, &flags, null);
        const client = std.mem.readInt(u32, &flags, .big);
        if (client != 1 and client != 3) return error.InvalidFlags;

        const name = self.server.name;
        while (!self.server.stopping.isSet()) {
            var header: [16]u8 = undefined;
            try Socket.readExact(fd, &header, null);
            if (!std.mem.eql(u8, header[0..8], "IHAVEOPT")) return error.InvalidMagic;
            const option: Option = @fromBackingInt(std.mem.readInt(u32, header[8..12], .big));
            const length = std.mem.readInt(u32, header[12..16], .big);
            if (length > max_option) return error.OptionTooLarge;
            const data = self.data[0..length];
            try Socket.readExact(fd, data, null);

            switch (option) {
                .abort => {
                    try self.reply(fd, option, .ack, "");
                    return false;
                },
                .list => {
                    if (length != 0) {
                        try self.reply(fd, option, .invalid, "");
                        continue;
                    }
                    std.mem.writeInt(u32, self.data[0..4], @intCast(name.len), .big);
                    @memcpy(self.data[4..][0..name.len], name);
                    try self.reply(fd, option, .server, self.data[0 .. 4 + name.len]);
                    try self.reply(fd, option, .ack, "");
                },
                .info, .go => if (try self.info(fd, option, data)) return true,
                .export_name => {
                    if (!std.mem.eql(u8, name, data)) return error.UnknownExport;
                    var export_data: [134]u8 = @splat(0);
                    self.exportInfo(export_data[0..10]);
                    try self.send(fd, if (client == 1) &export_data else export_data[0..10]);
                    return true;
                },
                _ => try self.reply(fd, option, .unsupported, ""),
            }
        }
        return false;
    }

    fn serve(self: *Worker, fd: Socket.File) !void {
        if (!try self.negotiate(fd)) return;

        while (!self.server.stopping.isSet()) {
            var header: [28]u8 = undefined;
            try Socket.readExact(fd, &header, null);
            if (std.mem.readInt(u32, header[0..4], .big) != 0x25609513) return error.InvalidMagic;
            const flags = std.mem.readInt(u16, header[4..6], .big);
            const command: Command = @fromBackingInt(std.mem.readInt(u16, header[6..8], .big));
            const offset = std.mem.readInt(u64, header[16..24], .big);
            const length = std.mem.readInt(u32, header[24..28], .big);

            if (command == .disc) return;
            if (command == .write) {
                if (length > max_block) return error.WriteTooLarge;
                try Socket.readExact(fd, self.data[0..length], null);
            }
            if (self.server.stopping.isSet()) return;

            var response: [16]u8 = undefined;
            std.mem.writeInt(u32, response[0..4], 0x67446698, .big);
            @memcpy(response[8..16], header[8..16]);
            var code: u32 = 0;
            self.execute(command, flags, offset, length) catch |err| {
                code = switch (err) {
                    error.NoSpaceLeft => 28,
                    error.InvalidRequest, error.OutOfBounds => 22,
                    error.ShuttingDown => 108,
                    else => 5,
                };
            };

            std.mem.writeInt(u32, response[4..8], code, .big);
            try self.send(fd, &response);
            if (code == 0 and command == .read) try self.send(fd, self.data[0..length]);
        }
    }

    fn execute(self: *Worker, command: Command, flags: u16, offset: u64, length: u32) !void {
        const node = self.server.node;
        switch (command) {
            .flush => {
                if (flags != 0 or offset != 0 or length != 0) return error.InvalidRequest;
                _ = try node.submit(.flush, null);
                return;
            },
            .read => if (flags != 0) return error.InvalidRequest,
            .write, .trim => if (flags & ~fua != 0) return error.InvalidRequest,
            else => return error.InvalidRequest,
        }
        if (length == 0 or length > max_block or length % types.block_size != 0 or
            offset % types.block_size != 0 or length > self.server.size -| offset) return error.InvalidRequest;

        var pos: usize = 0;
        while (pos < length) : (pos += types.block_size) {
            const id: types.BlockId = .{ .value = (offset + pos) / types.block_size };
            const block = self.data[pos..][0..types.block_size];
            switch (command) {
                .read => block.* = (try node.submit(.{ .read = .{ .block_id = id } }, null)).block,
                .write => {
                    const write: Protocol.Write = .{ .block_id = id, .data = block.* };
                    const last = pos + types.block_size == length;
                    _ = try node.submit(if (flags == fua and last) .{ .fua_write = write } else .{ .write = write }, null);
                },
                .trim => _ = try node.submit(.{ .discard = id }, null),
                else => unreachable,
            }
        }
        if (command == .trim and flags == fua) _ = try node.submit(.flush, null);
    }
};

fn parseInfo(data: []const u8) !struct { name: []const u8, want_name: bool } {
    if (data.len < 6) return error.InvalidRequest;
    const length = std.mem.readInt(u32, data[0..4], .big);
    if (length > data.len - 6) return error.InvalidRequest;
    const rest = data[4 + length ..];
    const count: usize = std.mem.readInt(u16, rest[0..2], .big);
    if (rest.len != 2 + count * 2) return error.InvalidRequest;

    var want_name = false;
    for (0..count) |i| {
        if (std.mem.readInt(u16, rest[2 + i * 2 ..][0..2], .big) == 1) want_name = true;
    }
    return .{ .name = data[4..][0..length], .want_name = want_name };
}
