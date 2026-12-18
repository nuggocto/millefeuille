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

pub const Wait = struct {
    deadline: ?u64 = null,
    stop_fd: ?File = null,
};

pub fn stopReading(fd: File) void {
    _ = linux.shutdown(fd, linux.SHUT.RD);
}

pub fn createStopEvent() !File {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.EventFailed;
    return @intCast(rc);
}

pub fn signalStopEvent(fd: File) void {
    const one: u64 = 1;
    while (linux.errno(linux.write(fd, std.mem.asBytes(&one), 8)) == .INTR) {}
}

pub const Listener = struct {
    fd: File,
    addr: linux.sockaddr.un,

    pub fn listen(path: []const u8, backlog: u32) !Listener {
        const addr = try address(path);
        const fd = try socket(0);
        errdefer close(fd);

        if (linux.errno(linux.fchmod(fd, 0o600)) != .SUCCESS) return error.BindFailed;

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
                .INTR, .CONNABORTED, .AGAIN => continue,
                .MFILE, .NFILE, .NOMEM, .NOBUFS => return error.TransientAcceptFailed,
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

pub fn sleepMs(ms: u32) void {
    var req: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((@as(u64, ms % 1000)) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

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

    while (true) {
        switch (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)))) {
            .SUCCESS => return fd,
            .INTR => continue,
            else => return error.ConnectFailed,
        }
    }
}

pub fn now() !u64 {
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) return error.ClockFailed;
    return @intCast(ts.sec * std.time.ns_per_s + ts.nsec);
}

fn waitReady(fd: File, events: i16, wait: Wait) !void {
    var fds: [2]linux.pollfd = .{
        .{ .fd = fd, .events = events, .revents = 0 },
        .{ .fd = wait.stop_fd orelse -1, .events = linux.POLL.IN, .revents = 0 },
    };
    const count: usize = if (wait.stop_fd != null) 2 else 1;
    while (true) {
        var timeout: linux.timespec = undefined;
        const timeout_ptr: ?*linux.timespec = if (wait.deadline) |deadline| blk: {
            const left = deadline -| try now();
            timeout = .{
                .sec = @intCast(left / std.time.ns_per_s),
                .nsec = @intCast(left % std.time.ns_per_s),
            };
            break :blk &timeout;
        } else null;

        const rc = linux.ppoll(&fds, count, timeout_ptr, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.OutcomeUnknown;
                if (wait.stop_fd != null and fds[1].revents != 0) return error.ConnectionClosed;
                return;
            },
            .INTR => continue,
            else => return error.ConnectionClosed,
        }
    }
}

pub fn sendAll(fd: File, bytes: []const u8, wait: Wait) !void {
    const flags = linux.MSG.NOSIGNAL | @as(u32, if (wait.deadline != null or wait.stop_fd != null) linux.MSG.DONTWAIT else 0);
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, flags, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ConnectionClosed;
                sent += rc;
            },
            .INTR => continue,
            .AGAIN => try waitReady(fd, linux.POLL.OUT, wait),
            else => return error.ConnectionClosed,
        }
    }
}

pub fn readExact(fd: File, bytes: []u8, deadline: ?u64) !void {
    var received: usize = 0;
    while (received < bytes.len) {
        if (deadline) |end| try waitReady(fd, linux.POLL.IN, .{ .deadline = end });
        const rc = linux.read(fd, bytes[received..].ptr, bytes.len - received);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.ConnectionClosed,
            .INTR => continue,
            .AGAIN => {
                try waitReady(fd, linux.POLL.IN, .{ .deadline = deadline });
                continue;
            },
            else => return error.ConnectionClosed,
        }
        received += rc;
    }
}

pub fn receiveFrame(fd: File, buffer: *Protocol.Buffer, direction: Protocol.Direction, timeout_ns: ?u64) ![]const u8 {
    const deadline = if (timeout_ns) |ns| try now() +| ns else null;
    return receiveFrameDeadline(fd, buffer, direction, deadline);
}

pub fn receiveFrameDeadline(fd: File, buffer: *Protocol.Buffer, direction: Protocol.Direction, deadline: ?u64) ![]const u8 {
    const header = buffer[0..Protocol.header_size];
    try readExact(fd, header, deadline);

    const size = try Protocol.frameSize(header, direction);
    try readExact(fd, buffer[Protocol.header_size..size], deadline);
    return buffer[0..size];
}
