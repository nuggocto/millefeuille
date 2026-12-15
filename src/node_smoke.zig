const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const Client = @import("node_client.zig");
const NbdClient = @import("nbd_test.zig").Client;
const PosixStorage = @import("storage_posix.zig");
const types = @import("types.zig");

const Stop = enum { term, interrupt, wire };

fn waitReadable(fd: linux.fd_t) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
    while (true) {
        const rc = linux.poll(&fds, 1, 10000);
        if (linux.errno(rc) == .INTR) continue;
        if (rc != 1) return error.ChildTimeout;
        return;
    }
}

fn reap(pid: linux.pid_t) !u32 {
    var status: i32 = undefined;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        if (rc != pid) return error.WaitFailed;
        return @bitCast(status);
    }
}

fn checkObserver(init: std.process.Init, tui: []const u8, socket: []const u8, client: *Client) !void {
    const snapshot = try client.createSnapshot();
    try testing.expectEqual(1, snapshot.value);
    const data: types.Block = @splat(0x7f);
    _ = try client.write(.{ .value = 2 }, &data);
    const before = try client.status();

    const result = try std.process.run(init.gpa, init.io, .{
        .argv = &.{ tui, "--socket", socket, "--once" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer init.gpa.free(result.stdout);
    defer init.gpa.free(result.stderr);

    try testing.expect(result.term == .exited and result.term.exited == 0);
    for ([_][]const u8{
        "HEALTHY", "accepted 3", "os_written 3", "durable 2", "unflushed 1",
        "/ 1MiB",  "IDLE",       "1/16",         "IDs 1",
    }) |fragment| try testing.expect(std.mem.find(u8, result.stdout, fragment) != null);

    try testing.expectEqualDeep(before, try client.status());
    const list = try client.listSnapshots();
    try testing.expectEqualSlices(types.SnapshotId, &.{snapshot}, list.items());
    var out: types.Block = undefined;
    try client.read(.{ .value = 2 }, &out);
    try testing.expectEqualSlices(u8, &data, &out);
}

fn run(init: std.process.Init, binary: [:0]const u8, tui: []const u8, path: [:0]const u8, stop: Stop) !void {
    var bin_buf: [108]u8 = undefined;
    const socket = try std.fmt.bufPrintSentinel(&bin_buf, "{s}/node.sock", .{path}, 0);
    var nbd_buf: [108]u8 = undefined;
    const nbd = try std.fmt.bufPrintSentinel(&nbd_buf, "{s}/nbd.sock", .{path}, 0);

    var pipe: [2]linux.fd_t = undefined;
    if (linux.pipe2(&pipe, .{}) != 0) return error.PipeFailed;
    defer _ = linux.close(pipe[0]);
    var fd_buf: [16]u8 = undefined;
    const ready = std.fmt.bufPrintSentinel(&fd_buf, "{d}", .{pipe[1]}, 0) catch unreachable;
    const base = [_]?[*:0]const u8{
        binary.ptr,
        "--dir",
        path.ptr,
        "--ready-fd",
        ready.ptr,
        "--nbd-socket",
        nbd.ptr,
        "--export-name",
        "disk",
    };
    const dual = [_]?[*:0]const u8{ "--socket", socket.ptr };
    const create = [_]?[*:0]const u8{ "--init", "--blocks", "8", "--segment-bytes", "16384", "--capacity-bytes", "1048576" };
    var args: [base.len + dual.len + create.len:null]?[*:0]const u8 = @splat(null);
    @memcpy(args[0..base.len], &base);
    if (stop != .interrupt) @memcpy(args[base.len..][0..dual.len], &dual);
    if (stop == .term) @memcpy(args[base.len + dual.len ..], &create);

    const parent = linux.getpid();
    const rc = linux.fork();
    if (rc == 0) {
        _ = linux.close(pipe[0]);
        if (linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or
            linux.getppid() != parent) linux.exit(3);
        _ = linux.execve(binary.ptr, &args, &.{null});
        linux.exit(127);
    }

    _ = linux.close(pipe[1]);
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    const pid: linux.pid_t = @intCast(rc);
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(pid, .KILL);
        _ = reap(pid) catch @panic("could not reap node");
    };

    const handle = linux.pidfd_open(pid, 0);
    if (linux.errno(handle) != .SUCCESS) return error.PidFdFailed;
    const pid_fd: linux.fd_t = @intCast(handle);
    defer _ = linux.close(pid_fd);
    try waitReadable(pipe[0]);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(1, linux.read(pipe[0], &byte, 1));
    try testing.expectEqual('R', byte[0]);

    var disk = try NbdClient.connect(nbd, 3);
    defer disk.close();
    try disk.info(7, "disk", 8 * types.block_size);
    const a: types.Block = @splat(0xab);
    const b: types.Block = @splat(0xcd);
    var out: types.Block = undefined;
    if (stop == .term) try disk.write(0, &a, 1, 0);
    try disk.read(0, &out);
    try testing.expectEqualSlices(u8, &a, &out);

    if (stop == .interrupt) {
        try disk.read(types.block_size, &out);
        try testing.expectEqualSlices(u8, &b, &out);
        if (linux.kill(pid, .INT) != 0) return error.KillFailed;
    } else {
        var client = try Client.connect(socket);
        defer client.close();
        client.timeout_ns = 5 * std.time.ns_per_s;
        const status = try client.status();
        try testing.expectEqual(1048576, status.capacity_bytes);
        try client.read(.{ .value = 0 }, &out);
        try testing.expectEqualSlices(u8, &a, &out);
        if (stop == .term) {
            _ = try client.fuaWrite(.{ .value = 1 }, &b);
            try disk.read(types.block_size, &out);
            try testing.expectEqualSlices(u8, &b, &out);
            try checkObserver(init, tui, socket, &client);
            if (linux.kill(pid, .TERM) != 0) return error.KillFailed;
        } else try client.shutdown();
    }

    try waitReadable(pid_fd);
    const status = try reap(pid);
    reaped = true;
    try testing.expect(linux.W.IFEXITED(status));
    try testing.expectEqual(0, linux.W.EXITSTATUS(status));
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const io = init.io;
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "/tmp/millefeuille-node-{x}", .{nonce}, 0);
    try std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, path) catch @panic("smoke cleanup failed");

    var posix: PosixStorage = .{ .dir = try PosixStorage.openLabDir(path) };
    defer posix.dir.close(io);
    for ([_]Stop{ .term, .interrupt, .wire }) |stop| {
        try run(init, args[1], args[2], path, stop);
        try testing.expectError(error.FileNotFound, posix.storage().statPath("node.sock"));
        try testing.expectError(error.FileNotFound, posix.storage().statPath("nbd.sock"));
    }

    var status: i32 = undefined;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.waitpid(-1, &status, linux.W.NOHANG)));
}
