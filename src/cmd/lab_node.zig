const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const LabNode = @This();

io: Io,
node: []const u8,
lab: []const u8,
binary: []const u8,
socket: []const u8,
child: ?std.process.Child = null,
interrupted: ?*const std.atomic.Value(u8) = null,

fn checkSignal(self: *const LabNode) !void {
    if (self.interrupted) |status| {
        if (status.load(.monotonic) != 0) return error.Interrupted;
    }
}

fn waitReady(self: *LabNode, fd: linux.fd_t) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
    while (true) {
        try self.checkSignal();
        const rc = linux.poll(&fds, 1, 10000);
        if (linux.errno(rc) == .INTR) continue;
        if (rc == 0) return error.NodeReadinessTimeout;
        if (rc != 1) return error.PollFailed;

        var byte: [1]u8 = undefined;
        if (linux.read(fd, &byte, 1) != 1 or byte[0] != 'R') return error.NodeNotReady;
        return;
    }
}

pub fn start(self: *LabNode, comptime options: []const []const u8) !void {
    try self.checkSignal();
    var pipe: [2]linux.fd_t = undefined;
    if (linux.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer _ = linux.close(pipe[0]);

    {
        defer _ = linux.close(pipe[1]);
        var buffer: [16]u8 = undefined;
        const fd = try std.fmt.bufPrint(&buffer, "{d}", .{pipe[1]});
        const base = [_][]const u8{
            self.node, "--dir", self.lab, "--socket", self.binary, "--nbd-socket", self.socket, "--ready-fd", fd,
        };
        const args = base ++ options;

        self.child = try std.process.spawn(self.io, .{
            .exe = .{ .path = .cwd() },
            .argv = args,
            .inherit_files = &.{.{ .handle = pipe[1], .flags = .{ .nonblocking = false } }},
        });
    }

    try self.waitReady(pipe[0]);
    for ([_][]const u8{ self.binary, self.socket }) |path| {
        const stat = try Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false });
        if (stat.kind != .unix_domain_socket) return error.NodeNotReady;
    }
}

fn waitExit(pid_fd: linux.fd_t) bool {
    var fds = [_]linux.pollfd{.{ .fd = pid_fd, .events = linux.POLL.IN }};
    while (true) {
        const rc = linux.poll(&fds, 1, 10000);
        if (linux.errno(rc) == .INTR) continue;
        return rc == 1;
    }
}

pub fn stop(self: *LabNode) !void {
    var child = self.child orelse return;
    self.child = null;
    errdefer child.kill(self.io);

    const pid = child.id.?;
    const pid_rc = linux.pidfd_open(pid, 0);
    const pid_fd: ?linux.fd_t = if (linux.errno(pid_rc) == .SUCCESS) @intCast(pid_rc) else null;
    defer if (pid_fd) |fd| {
        _ = linux.close(fd);
    };

    const sent = linux.kill(pid, .TERM);
    var killed = false;
    if (pid_fd) |fd| {
        if (!waitExit(fd)) {
            _ = linux.kill(pid, .KILL);
            killed = true;
        }
    }

    const term = try child.wait(self.io);
    if (sent != 0 or killed or !term.success()) {
        std.debug.print("node did not stop cleanly ({f})\n", .{term});
        return error.NodeStopFailed;
    }

    for ([_][]const u8{ self.binary, self.socket }) |path| {
        _ = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return error.SocketLeftBehind;
    }
}
