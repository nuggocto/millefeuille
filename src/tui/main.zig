const std = @import("std");
const Args = @import("args");
const linux = std.os.linux;
const mf = @import("millefeuille");
const vaxis = @import("vaxis");
const Model = @import("model.zig");
const View = @import("view.zig");
const Palette = @import("palette.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const help =
    \\Usage: millefeuille-tui --socket PATH [--interval-ms N] [--theme auto|dark|light] [--no-motion] [--once]
    \\       millefeuille-tui --help
    \\
    \\Read node status and snapshot IDs every 100 ms by default (minimum 25 ms).
    \\Auto theme uses Kanagawa Dragon on dark terminals and Rose Pine Dawn on light terminals.
    \\Use --once for a plain text report. Press r to refresh, m for motion, t for theme, q to quit.
    \\
;

const Options = struct {
    model: Model,
    theme: Palette.Preference = .auto,
    once: bool = false,

    fn parse(argv: []const [:0]const u8) !Options {
        var options: Options = .{ .model = .{ .socket = "" } };
        var args: Args = .{ .remaining = argv };
        while (args.next()) |key| {
            if (key.setFlag("--once", &options.once, true)) continue;
            if (key.setFlag("--no-motion", &options.model.motion, false)) continue;

            if (key.is("--socket")) {
                options.model.socket = (try args.value(.any)).text;
            } else if (key.is("--interval-ms")) {
                options.model.interval_ms = try (try args.value(.any)).unsigned(u32);
                if (options.model.interval_ms < 25) return error.IntervalTooShort;
            } else if (key.is("--theme")) {
                options.theme = try Palette.parsePreference((try args.value(.any)).text);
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

fn sampleWith(io: std.Io, client: *mf.NodeClient) !Model.Sample {
    const timeout_ms = 500;
    const deadline = now(io) + timeout_ms;
    client.timeout_ns = timeout_ms * std.time.ns_per_ms;

    const status = try client.status();
    if (status.snapshot_count == 0) return .{ .status = status, .snapshots = .{} };

    const remaining = deadline - now(io);
    if (remaining <= 0) return error.OutcomeUnknown;
    client.timeout_ns = @as(u64, @intCast(remaining)) * std.time.ns_per_ms;

    return .{ .status = status, .snapshots = try client.listSnapshots() };
}

fn sample(io: std.Io, path: []const u8) !Model.Sample {
    var client = try mf.NodeClient.connectBounded(path, 500 * std.time.ns_per_ms);
    defer client.close();
    return sampleWith(io, &client);
}

fn poll(io: std.Io, model: *Model) void {
    const result = sample(io, model.socket);
    model.observe(result, now(io));
}

const Event = union(enum) {
    quit,
    tick,
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    color_scheme: vaxis.Color.Scheme,
    color_report: vaxis.Color.Report,
    observation: struct { result: anyerror!Model.Sample, time: i64 },
};

fn watch(loop: *vaxis.Loop(Event), refresh: *std.Io.Event, socket: []const u8, interval: u32) void {
    var client: ?mf.NodeClient = null;
    defer if (client) |*open| open.close();

    while (true) {
        const result: anyerror!Model.Sample = blk: {
            if (client == null) {
                client = mf.NodeClient.connectBounded(socket, 500 * std.time.ns_per_ms) catch |err| break :blk err;
            }
            break :blk sampleWith(loop.io, &client.?) catch |err| {
                client.?.close();
                client = null;
                break :blk err;
            };
        };
        loop.postEvent(.{ .observation = .{ .result = result, .time = now(loop.io) } }) catch return;

        refresh.waitTimeout(loop.io, .{
            .duration = .{ .clock = .awake, .raw = .fromMilliseconds(interval) },
        }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return,
        };
        refresh.reset();
    }
}

const Ticker = struct {
    enabled: bool,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,

    fn setEnabled(self: *Ticker, io: std.Io, enabled: bool) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        self.enabled = enabled;
        self.changed.signal(io);
    }

    fn run(self: *Ticker, loop: *vaxis.Loop(Event)) void {
        const io = loop.io;
        self.mutex.lock(io) catch return;
        defer self.mutex.unlock(io);

        while (true) {
            const timeout: std.Io.Timeout = if (self.enabled)
                .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(100) } }
            else
                .none;

            self.changed.waitTimeout(io, &self.mutex, timeout) catch |err| switch (err) {
                error.Canceled => return,
                error.Timeout => if (self.enabled) {
                    _ = loop.tryPostEvent(.tick) catch return;
                },
            };
        }
    }
};

fn watchSignals(loop: *vaxis.Loop(Event), signals: std.Io.File) void {
    var info: linux.signalfd_siginfo = undefined;
    _ = signals.readStreaming(loop.io, &.{std.mem.asBytes(&info)}) catch |err| {
        if (err == error.Canceled) return;
        std.log.err("signal read failed: {t}", .{err});
    };
    loop.postEvent(.quit) catch return;
}

fn interactive(init: std.process.Init, model: *Model, theme: Palette.Preference) !void {
    const io = init.io;
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .INT);
    linux.sigaddset(&mask, .TERM);
    var previous: linux.sigset_t = undefined;
    std.posix.sigprocmask(linux.SIG.BLOCK, &mask, &previous);
    defer std.posix.sigprocmask(linux.SIG.SETMASK, &previous, null);

    const signals: std.Io.File = .{
        .handle = try std.posix.signalfd(-1, &mask, linux.SFD.CLOEXEC),
        .flags = .{ .nonblocking = false },
    };
    defer signals.close(io);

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

    var signal_watcher = try io.concurrent(watchSignals, .{ &loop, signals });
    defer signal_watcher.cancel(io);

    try vx.enterAltScreen(writer);
    try vx.queryTerminal(writer, .fromMilliseconds(500));

    const rgb = vx.caps.rgb or Palette.isTruecolor(init.environ_map.get("COLORTERM"));
    var follow_terminal = theme == .auto;
    var scheme: Palette.Scheme = switch (theme) {
        .dark => .dark,
        .light => .light,
        .auto => Palette.schemeFromEnv(init.environ_map.get("COLORFGBG")),
    };
    if (follow_terminal) {
        if (vx.caps.color_scheme_updates) {
            try vx.subscribeToColorSchemeUpdates(writer);
        } else {
            try vx.queryColor(writer, .bg);
        }
    }

    var refresh: std.Io.Event = .unset;
    var watcher = try io.concurrent(watch, .{ &loop, &refresh, model.socket, model.interval_ms });
    defer watcher.cancel(io);

    var ticker: Ticker = .{ .enabled = model.motion };
    var clock = try io.concurrent(Ticker.run, .{ &ticker, &loop });
    defer clock.cancel(io);

    var view: View = .{ .palette = Palette.init(scheme, rgb) };
    var tick: u64 = 0;

    while (true) {
        var redraw = false;
        var event = try loop.nextEvent();

        while (true) {
            switch (event) {
                .quit => return,

                .tick => if (model.motion) {
                    tick +%= 1;
                    redraw = true;
                },

                .key_press => |key| {
                    if (key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) return;
                    if (key.matches('r', .{})) refresh.set(io);

                    if (key.matches('m', .{})) {
                        model.motion = !model.motion;
                        ticker.setEnabled(io, model.motion);
                        redraw = true;
                    }

                    if (key.matches('t', .{})) {
                        follow_terminal = false;
                        scheme = if (scheme == .dark) .light else .dark;
                        view.palette = Palette.init(scheme, rgb);
                        redraw = true;
                    }
                },

                .winsize => |size| {
                    try vx.resize(init.gpa, writer, size);
                    redraw = true;
                },

                .color_scheme => |detected| {
                    if (follow_terminal and scheme != detected) {
                        scheme = detected;
                        view.palette = Palette.init(scheme, rgb);
                        redraw = true;
                    }
                },

                .color_report => |report| {
                    if (follow_terminal and report.kind == .bg) {
                        const detected = Palette.schemeFromRgb(report.value);
                        if (scheme != detected) {
                            scheme = detected;
                            view.palette = Palette.init(scheme, rgb);
                            redraw = true;
                        }
                    }
                },

                .observation => |update| {
                    model.observe(update.result, update.time);
                    redraw = true;
                },
            }

            event = try loop.tryEvent() orelse break;
        }

        if (redraw) {
            view.draw(vx.window(), model, tick);
            try vx.render(writer);
            try writer.flush();
        }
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

    try interactive(init, &options.model, options.theme);
    return 0;
}

test "poll options require a socket and enforce the minimum interval" {
    const testing = std.testing;
    try testing.expectError(error.MissingSocket, Options.parse(&.{"--once"}));
    try testing.expectError(error.IntervalTooShort, Options.parse(&.{ "--socket", "a", "--interval-ms", "24" }));
    try testing.expectError(error.InvalidTheme, Options.parse(&.{ "--socket", "a", "--theme", "sepia" }));
    const options = try Options.parse(&.{ "--once", "--no-motion", "--theme", "light", "--socket", "b", "--interval-ms", "25" });
    try testing.expect(options.once and !options.model.motion);
    try testing.expectEqual(.light, options.theme);
    try testing.expectEqual(25, options.model.interval_ms);
    const defaults = try Options.parse(&.{ "--socket", "c" });
    try testing.expectEqual(100, defaults.model.interval_ms);
    try testing.expectEqual(.auto, defaults.theme);
}

test {
    _ = Model;
    _ = View;
}
