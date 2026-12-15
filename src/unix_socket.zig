const std = @import("std");
const linux = std.os.linux;
const Protocol = @import("protocol.zig");

pub const File = linux.fd_t;

fn address(path: []const u8) !linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn socket(flags: u32) !File {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | flags, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    return @intCast(rc);
}

pub fn close(fd: File) void {
    _ = linux.close(fd);
}

pub fn stopReading(fd: File) void {
    _ = linux.shutdown(fd, linux.SHUT.RD);
}

pub const Listener = struct {
    fd: File,
    addr: linux.sockaddr.un,

    pub fn listen(path: []const u8, backlog: u32) !Listener {
        const addr = try address(path);
        const fd = try socket(0);
        errdefer close(fd);

        switch (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) {
            .SUCCESS => {},
            .ADDRINUSE => return error.AddressInUse,
            else => return error.BindFailed,
        }
        errdefer _ = linux.unlink(@ptrCast(&addr.path));

        if (linux.listen(fd, backlog) != 0) return error.ListenFailed;
        return .{ .fd = fd, .addr = addr };
    }

    pub fn accept(self: *const Listener) !File {
        while (true) {
            const rc = linux.accept4(self.fd, null, null, linux.SOCK.CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR, .CONNABORTED => continue,
                else => return error.AcceptFailed,
            }
        }
    }

    pub fn deinit(self: *const Listener) !void {
        close(self.fd);
        switch (linux.errno(linux.unlink(@ptrCast(&self.addr.path)))) {
            .SUCCESS, .NOENT => {},
            else => return error.UnlinkFailed,
        }
    }
};

pub fn connect(path: []const u8) !File {
    return connectWithFlags(path, 0);
}

pub fn connectNonblocking(path: []const u8) !File {
    return connectWithFlags(path, linux.SOCK.NONBLOCK);
}

fn connectWithFlags(path: []const u8, flags: u32) !File {
    const addr = try address(path);
    const fd = try socket(flags);
    errdefer close(fd);

    if (linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)) != 0) return error.ConnectFailed;
    return fd;
}

pub fn sendAll(fd: File, bytes: []const u8, nonblocking: bool) !void {
    const flags = linux.MSG.NOSIGNAL | @as(u32, if (nonblocking) linux.MSG.DONTWAIT else 0);
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, flags, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.ConnectionClosed,
            .INTR => continue,
            else => return error.ConnectionClosed,
        }
        sent += rc;
    }
}

pub fn now() !u64 {
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) return error.ClockFailed;
    return @intCast(ts.sec * std.time.ns_per_s + ts.nsec);
}

fn waitReadable(fd: File, deadline: u64) !void {
    var pollfd: linux.pollfd = .{ .fd = fd, .events = linux.POLL.IN };
    while (true) {
        const left = deadline -| try now();
        var timeout: linux.timespec = .{
            .sec = @intCast(left / std.time.ns_per_s),
            .nsec = @intCast(left % std.time.ns_per_s),
        };
        const rc = linux.ppoll(@ptrCast(&pollfd), 1, &timeout, null);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.OutcomeUnknown else return,
            .INTR => continue,
            else => return error.ConnectionClosed,
        }
    }
}

pub fn readExact(fd: File, bytes: []u8, deadline: ?u64) !void {
    var received: usize = 0;
    while (received < bytes.len) {
        if (deadline) |end| try waitReadable(fd, end);
        const rc = linux.read(fd, bytes[received..].ptr, bytes.len - received);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.ConnectionClosed,
            .INTR => continue,
            else => return error.ConnectionClosed,
        }
        received += rc;
    }
}

pub fn receiveFrame(fd: File, buffer: *Protocol.Buffer, direction: Protocol.Direction, timeout_ns: ?u64) ![]const u8 {
    const deadline = if (timeout_ns) |ns| try now() +| ns else null;
    const header = buffer[0..Protocol.header_size];
    try readExact(fd, header, deadline);

    const size = try Protocol.frameSize(header, direction);
    try readExact(fd, buffer[Protocol.header_size..size], deadline);
    return buffer[0..size];
}
