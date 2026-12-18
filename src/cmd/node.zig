const std = @import("std");
const Args = @import("args");
const linux = std.os.linux;
const mf = @import("millefeuille");

const usage =
    \\Usage: millefeuille-node --reset --dir PATH
    \\       millefeuille-node --dir PATH [--socket PATH] [--nbd-socket PATH]
    \\       [--export-name NAME] [--ready-fd FD]
    \\       [--init [--blocks N] [--segment-bytes N] [--capacity-bytes N]]
    \\       millefeuille-node --help
    \\
;

const Options = struct {
    dir: ?[:0]const u8 = null,
    initialize: bool = false,
    geometry: mf.Lab.Geometry = .{ .volume_id = undefined },
    socket: ?[]const u8 = null,
    nbd_socket: ?[]const u8 = null,
    export_name: []const u8 = "",
    ready_fd: ?linux.fd_t = null,

    fn parse(argv: []const [:0]const u8) !Options {
        var options: Options = .{};
        var geometry_set = false;

        var args: Args = .{ .remaining = argv };
        while (args.next()) |key| {
            if (key.setFlag("--init", &options.initialize, true)) continue;

            if (key.is("--dir")) {
                options.dir = (try args.value(.any)).text;
            } else if (key.is("--socket")) {
                options.socket = (try args.value(.any)).text;
            } else if (key.is("--nbd-socket")) {
                options.nbd_socket = (try args.value(.any)).text;
            } else if (key.is("--export-name")) {
                options.export_name = (try args.value(.any)).text;
            } else if (key.is("--ready-fd")) {
                options.ready_fd = try (try args.value(.any)).unsigned(linux.fd_t);
            } else if (key.is("--blocks")) {
                options.geometry.block_count = try (try args.value(.any)).unsigned(u64);
                geometry_set = true;
            } else if (key.is("--segment-bytes")) {
                options.geometry.segment_max_bytes = try (try args.value(.any)).unsigned(u64);
                geometry_set = true;
            } else if (key.is("--capacity-bytes")) {
                options.geometry.capacity_bytes = try (try args.value(.any)).unsigned(u64);
                geometry_set = true;
            } else return error.UnknownOption;
        }

        if (options.dir == null) return error.MissingDirectory;
        if (options.socket == null and options.nbd_socket == null) return error.MissingSocket;
        if (geometry_set and !options.initialize) return error.GeometryRequiresInit;
        return options;
    }
};

fn signalFd() !linux.fd_t {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .INT);
    linux.sigaddset(&mask, .TERM);
    if (linux.sigprocmask(linux.SIG.BLOCK, &mask, null) != 0) return error.SignalMaskFailed;

    const rc = linux.signalfd(-1, &mask, linux.SFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.SignalFdFailed;
    return @intCast(rc);
}

fn watchNode(node: *mf.Node, write_end: linux.fd_t) void {
    node.waitForShutdown();
    _ = linux.close(write_end);
}

fn waitForStop(signal_fd: linux.fd_t, read_end: linux.fd_t, ready: ?linux.fd_t) !void {
    if (ready) |fd| {
        defer _ = linux.close(fd);
        while (true) {
            const rc = linux.write(fd, "R", 1);
            if (linux.errno(rc) == .INTR) continue;
            if (rc != 1) return error.ReadyFailed;
            break;
        }
    }

    var fds = [_]linux.pollfd{
        .{ .fd = signal_fd, .events = linux.POLL.IN },
        .{ .fd = read_end, .events = linux.POLL.IN },
    };
    while (true) {
        const rc = linux.poll(&fds, fds.len, -1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return error.PollFailed;
        return;
    }
}

fn serve(init: std.process.Init, options: Options, volume: *mf.Volume, signal_fd: linux.fd_t) !void {
    const node = try mf.Node.init(init.gpa, init.io, volume, .{ .socket_path = options.socket });
    const result = runListeners(init.gpa, options, node, signal_fd);
    try node.deinit();
    try result;
}

fn runListeners(allocator: std.mem.Allocator, options: Options, node: *mf.Node, signal_fd: linux.fd_t) !void {
    var pipe: [2]linux.fd_t = undefined;
    if (linux.pipe2(&pipe, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer _ = linux.close(pipe[0]);

    const watcher = std.Thread.spawn(.{}, watchNode, .{ node, pipe[1] }) catch |err| {
        _ = linux.close(pipe[1]);
        return err;
    };
    defer {
        node.initiateShutdown();
        watcher.join();
    }

    const nbd = if (options.nbd_socket) |path| try mf.Nbd.init(allocator, node, .{
        .socket_path = path,
        .export_name = options.export_name,
    }) else null;

    const result = waitForStop(signal_fd, pipe[0], options.ready_fd);
    if (nbd) |server| try server.deinit();
    try result;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        return std.Io.File.stdout().writeStreamingAll(init.io, usage);
    }
    if (args.len == 4 and std.mem.eql(u8, args[1], "--reset") and std.mem.eql(u8, args[2], "--dir")) {
        var posix: mf.PosixStorage = .{ .dir = try mf.PosixStorage.openLabDir(args[3]) };
        defer posix.dir.close(init.io);
        return mf.Lab.reset(posix.storage(), init.gpa);
    }

    var options = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (options.ready_fd) |fd| {
        if (linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) != .SUCCESS) return error.InvalidReadyFd;
    }
    const signal_fd = try signalFd();
    defer _ = linux.close(signal_fd);

    var posix: mf.PosixStorage = .{ .dir = try mf.PosixStorage.openLabDir(options.dir.?) };
    defer posix.dir.close(init.io);
    const volume = if (options.initialize) blk: {
        try init.io.randomSecure(&options.geometry.volume_id);
        break :blk try mf.Volume.init(init.gpa, posix.storage(), options.geometry);
    } else try mf.Volume.open(init.gpa, posix.storage());

    const result = serve(init, options, volume, signal_fd);
    try volume.close();
    try result;
}
