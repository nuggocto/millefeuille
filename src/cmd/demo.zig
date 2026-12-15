const std = @import("std");
const mf = @import("millefeuille");
const LabNode = @import("lab_node.zig");
const linux = std.os.linux;
const Io = std.Io;

const usage =
    \\Usage: millefeuille-demo [--live] [--once] [--no-motion] [--theme auto|dark|light] [--node PATH] [--tui PATH]
    \\Start a private 4 MiB lab. Use --live to add synthetic writes and snapshots.
    \\
;

const Options = struct {
    node: []const u8 = "./zig-out/bin/millefeuille-node",
    tui: []const u8 = "./zig-out/bin/millefeuille-tui",
    theme: ?[]const u8 = null,
    live: bool = false,
    once: bool = false,
    motion: bool = true,

    fn parse(args: []const [:0]const u8) !Options {
        var options: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--live")) {
                options.live = true;
            } else if (std.mem.eql(u8, arg, "--once")) {
                options.once = true;
            } else if (std.mem.eql(u8, arg, "--no-motion")) {
                options.motion = false;
            } else if (std.mem.eql(u8, arg, "--theme")) {
                i += 1;
                if (i == args.len) return error.MissingTheme;
                const value = args[i];
                if (!std.mem.eql(u8, value, "auto") and !std.mem.eql(u8, value, "dark") and !std.mem.eql(u8, value, "light")) {
                    return error.InvalidTheme;
                }
                options.theme = value;
            } else if (std.mem.eql(u8, arg, "--node") or std.mem.eql(u8, arg, "--tui")) {
                i += 1;
                if (i == args.len) return error.MissingPath;
                if (std.mem.eql(u8, arg, "--node")) options.node = args[i] else options.tui = args[i];
            } else return error.UnknownOption;
        }
        return options;
    }
};

var foreground = std.atomic.Value(linux.pid_t).init(0);
var interrupted = std.atomic.Value(u8).init(0);

fn stop(signal: linux.SIG) callconv(.c) void {
    interrupted.store(if (signal == .INT) 130 else 143, .monotonic);
    const pid = foreground.load(.monotonic);
    if (pid > 0) _ = linux.kill(pid, .TERM);
}

const Traffic = struct {
    io: Io,
    client: mf.NodeClient,
    done: Io.Event = .unset,
    failure: ?anyerror = null,
    sequence: u64 = 0,

    fn write(self: *Traffic, count: usize) !void {
        for (0..count) |_| {
            const data: mf.types.Block = @splat(@intCast(1 + self.sequence % 255));
            self.sequence = (try self.client.write(.{ .value = self.sequence % 128 }, &data)).value;
        }
    }

    fn seed(self: *Traffic) !void {
        for (0..2) |_| {
            try self.write(48);
            _ = try self.client.createSnapshot();
        }
        try self.write(3);
    }

    fn paused(self: *Traffic, ms: i64) bool {
        self.done.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } }) catch |err| {
            return err != error.Timeout;
        };
        return true;
    }

    fn run(self: *Traffic) !void {
        const batches = [_]usize{ 1, 3, 5, 2, 1, 4 };
        var cycle: usize = 0;
        while (!self.paused(350)) {
            _ = try self.client.flush();
            if (self.paused(450)) break;
            if (cycle == batches.len) {
                const list = try self.client.listSnapshots();
                if (list.count >= 2) try self.client.deleteSnapshot(list.ids[0]);
                _ = try self.client.createSnapshot();
                cycle = 0;
            }
            try self.write(batches[cycle]);
            cycle += 1;
        }
    }

    fn worker(self: *Traffic) void {
        self.run() catch |err| {
            if (err != error.NoSpaceLeft) self.failure = err;
        };
    }
};

fn show(io: Io, options: Options, socket: []const u8) !void {
    var args = [_][]const u8{ options.tui, "--socket", socket, undefined, undefined, undefined, undefined };
    var count: usize = 3;
    if (options.once) {
        args[count] = "--once";
        count += 1;
    }
    if (!options.motion) {
        args[count] = "--no-motion";
        count += 1;
    }
    if (options.theme) |theme| {
        args[count] = "--theme";
        args[count + 1] = theme;
        count += 2;
    }

    var child = try std.process.spawn(io, .{ .exe = .{ .path = .cwd() }, .argv = args[0..count] });
    errdefer child.kill(io);
    foreground.store(child.id.?, .monotonic);
    defer foreground.store(0, .monotonic);
    if (interrupted.load(.monotonic) != 0) _ = linux.kill(child.id.?, .TERM);
    const term = try child.wait(io);
    if (!term.success()) return error.TuiFailed;
}

fn live(io: Io, options: Options, socket: []const u8) !void {
    var traffic: Traffic = .{ .io = io, .client = try mf.NodeClient.connectBounded(socket, std.time.ns_per_s) };
    defer traffic.client.close();
    try traffic.seed();

    const thread = try std.Thread.spawn(.{}, Traffic.worker, .{&traffic});
    const result = show(io, options, socket);
    traffic.done.set(io);
    thread.join();
    try result;
    if (traffic.failure) |err| return err;
}

fn run(init: std.process.Init, options: Options) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    const work = try std.fmt.allocPrint(arena, "/tmp/millefeuille-demo-{x}", .{nonce});
    var server: LabNode = .{
        .io = io,
        .node = options.node,
        .interrupted = &interrupted,
        .lab = try std.fmt.allocPrint(arena, "{s}/lab", .{work}),
        .binary = try std.fmt.allocPrint(arena, "{s}/node.sock", .{work}),
        .socket = try std.fmt.allocPrint(arena, "{s}/nbd.sock", .{work}),
    };

    try Io.Dir.createDirAbsolute(io, work, .fromMode(0o700));
    defer Io.Dir.cwd().deleteTree(io, work) catch |err| std.debug.print("cannot remove {s} ({t})\n", .{ work, err });
    try Io.Dir.createDirAbsolute(io, server.lab, .fromMode(0o700));
    errdefer server.stop() catch |err| std.debug.print("node cleanup failed ({t})\n", .{err});

    try server.start(&.{ "--init", "--blocks", "128", "--segment-bytes", "262144", "--capacity-bytes", "4194304" });
    if (options.live) try live(io, options, server.binary) else try show(io, options, server.binary);
    try server.stop();
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    const options = Options.parse(args[1..]) catch |err| {
        std.debug.print("{t}\n{s}", .{ err, usage });
        return 2;
    };

    const action: linux.Sigaction = .{ .handler = .{ .handler = stop }, .mask = linux.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    run(init, options) catch |err| {
        const status = interrupted.load(.monotonic);
        if (status != 0) return status;
        return err;
    };
    return interrupted.load(.monotonic);
}
