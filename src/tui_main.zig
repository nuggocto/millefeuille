const std = @import("std");
const mf = @import("millefeuille");
const vaxis = @import("vaxis");
const Model = @import("tui_model.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const help =
    \\Usage: millefeuille-tui --socket PATH [--interval-ms N] [--once]
    \\       millefeuille-tui --help
    \\
    \\Read node status and snapshot IDs every 250 ms by default (minimum 50 ms).
    \\Use --once for a plain text report. Press r to refresh or q to quit.
    \\
;

const Options = struct {
    model: Model,
    once: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var options: Options = .{ .model = .{ .socket = "" } };
        var index: usize = 0;
        while (index < args.len) {
            const flag = args[index];
            index += 1;
            if (std.mem.eql(u8, flag, "--once")) {
                options.once = true;
                continue;
            }

            if (index == args.len) return error.MissingValue;
            const value = args[index];
            index += 1;
            if (std.mem.eql(u8, flag, "--socket")) {
                options.model.socket = value;
            } else if (std.mem.eql(u8, flag, "--interval-ms")) {
                options.model.interval_ms = try std.fmt.parseUnsigned(u32, value, 10);
                if (options.model.interval_ms < 50) return error.IntervalTooShort;
            } else return error.UnknownOption;
        }

        if (options.model.socket.len == 0) return error.MissingSocket;
        if (options.model.socket.len >= 108) return error.NameTooLong;
        return options;
    }
};

fn now(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn sample(io: std.Io, path: []const u8) !Model.Sample {
    const timeout_ms = 500;
    const deadline = now(io) + timeout_ms;
    var client = try mf.NodeClient.connectBounded(path, timeout_ms * std.time.ns_per_ms);
    defer client.close();

    const status = try client.status();
    const remaining = deadline - now(io);
    if (remaining <= 0) return error.OutcomeUnknown;
    client.timeout_ns = @as(u64, @intCast(remaining)) * std.time.ns_per_ms;

    return .{ .status = status, .snapshots = try client.listSnapshots() };
}

fn poll(io: std.Io, model: *Model) void {
    const result = sample(io, model.socket);
    model.observe(result, now(io));
}

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
};

fn interactive(init: std.process.Init, model: *Model) !void {
    const io = init.io;
    var output: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &output);
    defer tty.deinit();

    const writer = tty.writer();
    var vx = try vaxis.init(io, init.gpa, init.environ_map, .{});
    defer vx.deinit(init.gpa, writer);

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();

    try vx.enterAltScreen(writer);
    try vx.queryTerminal(writer, .fromMilliseconds(500));

    var buffer: Model.Buffer = undefined;
    var next_poll = now(io);
    while (true) {
        var redraw = false;
        while (try loop.tryEvent()) |event| {
            switch (event) {
                .key_press => |key| {
                    if (key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) return;
                    if (key.matches('r', .{})) next_poll = now(io);
                },
                .winsize => |size| {
                    try vx.resize(init.gpa, writer, size);
                    redraw = true;
                },
            }
        }

        if (now(io) >= next_poll) {
            poll(io, model);
            next_poll = now(io) + model.interval_ms;
            redraw = true;
        }

        if (redraw) {
            try model.draw(vx.window(), &buffer);
            try vx.render(writer);
            try writer.flush();
        }

        const wait = @min(20, next_poll - now(io));
        if (wait > 0) try io.sleep(.fromMilliseconds(wait), .awake);
    }
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const stdout = std.Io.File.stdout();
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try stdout.writeStreamingAll(init.io, help);
        return 0;
    }

    var options = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}\n{s}", .{ @errorName(err), help });
        return 2;
    };

    if (options.once) {
        var buffer: Model.Buffer = undefined;
        poll(init.io, &options.model);
        try stdout.writeStreamingAll(init.io, try options.model.report(&buffer));
        return @intFromBool(options.model.observation == .disconnected);
    }

    try interactive(init, &options.model);
    return 0;
}

test "poll options require a socket and enforce the minimum interval" {
    const testing = std.testing;
    try testing.expectError(error.MissingSocket, Options.parse(&.{"--once"}));
    try testing.expectError(error.IntervalTooShort, Options.parse(&.{ "--socket", "a", "--interval-ms", "49" }));
    const options = try Options.parse(&.{ "--once", "--socket", "b", "--interval-ms", "50" });
    try testing.expect(options.once);
    try testing.expectEqual(50, options.model.interval_ms);
    try testing.expectEqual(250, (try Options.parse(&.{ "--socket", "c" })).model.interval_ms);
}

test {
    _ = Model;
}
