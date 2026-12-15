const std = @import("std");
const vaxis = @import("vaxis");
const Palette = @import("palette.zig");
const Model = @import("model.zig");

pub const Scene = enum { idle, stacking, compacting, alert, sleeping };
pub const cols = 26;
pub const rows = 11;

pub fn scene(model: *const Model) Scene {
    if (model.observation == .disconnected) return .sleeping;

    const s = model.observation.connected.status;
    if (!s.healthy or s.shutting_down or s.pressure != .normal) return .alert;
    if (s.compaction_active) return .compacting;
    if (s.accepted_seq != s.durable_seq or s.in_flight != 0) return .stacking;

    for (0..2) |age| {
        const delta = model.history.ago(age);
        if (delta.accepted != 0 or delta.durable != 0) return .stacking;
    }
    return .idle;
}

const Pose = struct {
    breathing: bool = false,
    eyes_closed: bool = false,
    lift: usize = 0,
    shift: usize = 0,
    overlay: ?[]const u8 = null,

    fn at(state: Scene, tick: u64, motion: bool) Pose {
        if (!motion) return .{};
        const phase: usize = tick % 20;
        var pose: Pose = .{
            .breathing = phase >= 8 and phase < 16,
            .eyes_closed = tick % 43 >= 41,
        };
        switch (state) {
            .idle => {},
            .stacking => {
                pose.lift = @min(6, phase, 13 -| phase) / 2 * 2;
                pose.shift = @min(8, (phase -| 4) * 2);
            },
            .compacting => pose.shift = (tick / 2 % 4) * 2,
            .alert => {
                pose.eyes_closed = false;
                pose.overlay = "!";
            },
            .sleeping => {
                pose.eyes_closed = true;
                pose.shift = phase / 5;
                pose.overlay = if (phase < 10) "z" else "Z";
            },
        }
        return pose;
    }
};

const Kind = enum(u3) {
    empty,
    pastry,
    apron,
    belly,
    fur,
    toque,
    ink,

    fn color(kind: Kind, palette: *const Palette) vaxis.Color {
        return switch (kind) {
            .empty => palette.paper,
            inline else => |k| @field(palette, @tagName(k)),
        };
    }
};

const Grid = struct {
    pixels: [rows * 2][cols * 2]Kind = @splat(@splat(.empty)),

    fn rect(self: *Grid, x: usize, y: usize, w: usize, h: usize, kind: Kind) void {
        for (self.pixels[y..][0..h]) |*row| @memset(row[x..][0..w], kind);
    }

    fn stamp(self: *Grid, x: usize, y: usize, lines: []const []const u8) void {
        for (lines, y..) |line, py| {
            for (line, x..) |ch, px| {
                self.pixels[py][px] = switch (ch) {
                    ' ' => continue,
                    'f' => .fur,
                    'c' => .belly,
                    'w' => .toque,
                    'g' => .apron,
                    'o' => .pastry,
                    'x' => .ink,
                    else => unreachable,
                };
            }
        }
    }

    fn marmot(self: *Grid, state: Scene, pose: Pose) void {
        self.stamp(0, 12, &.{
            "  fff   ffffffffffffffff",
            " fffff ffffccccccccccffff",
            " fffffffffggccccccccggffff",
            "  ffffffffggggggggggggffff",
            "  cccfffccggggggggggggccfff",
            "   ccfffccggggccccggggccfff",
            "     ffffggggggggggggggfff",
            "      fffggggggggggggggfff",
            "      fffff          fffff",
            "       ffff          ffff",
        });

        const y: usize = @as(usize, @intFromBool(pose.breathing)) + if (state == .sleeping) @as(usize, 3) else 0;
        self.stamp(4, y, &.{
            "     www wwwwww www",
            "   wwwwwwwwwwwwwwwwww",
            "  wwwwwwwwwwwwwwwwwwww",
            "    wwwwwwwwwwwwwwww",
            " ff   wwwwwwwwwwww   ff",
            "ffff  cccccccccccc  ffff",
            "fccffffffffffffffffffccf",
            " ffffffffffffffffffffff",
            "  ffffffffffffffffffff",
            " fffffffffccccffffffffff",
            " ffffffcccxxxxcccffffff",
            " ffffccccccxxccccccffff",
            "  fffccccccwwccccccfff",
            "    fffccccwwccccfff",
        });
        const eye_y = y + 8;
        for ([_]usize{ 10, 20 }) |x| {
            if (pose.eyes_closed) {
                self.rect(x, eye_y + 1, 3, 1, .ink);
            } else {
                self.rect(x, eye_y, 2, 2, .ink);
                self.rect(x, eye_y, 1, 1, .toque);
            }
        }

        if (state == .compacting) {
            self.stamp(12, 14, &.{
                "xxxxxxxxxxxxxx",
                "xwwwwwxxwwwwwx",
                "xwxxxwxxwxxxwx",
                "xwwwwwxxwwwwwx",
                "xwxxxwxxwxxxwx",
                " xxxxx  xxxxx ",
            });
            self.rect(14 + pose.shift, 17, 2, 1, .apron);
        } else if (state == .stacking and pose.shift < 8) {
            self.rect(24, 14 - pose.lift, 6 + pose.shift, 3, .fur);
            self.rect(28 + pose.shift, 14 - pose.lift, 3, 2, .belly);
        } else if (state == .sleeping) {
            self.rect(10, 18, 12, 2, .belly);
        } else if (state == .alert) {
            self.rect(8, y + 7, 4, 1, .ink);
            self.rect(20, y + 7, 4, 1, .ink);
        }
    }

    fn layer(self: *Grid, x: usize, y: usize) void {
        self.stamp(x, y, &.{
            "  oooooooooooooo  ",
            " oooooooooooooooo ",
            "  cccccccccccccc  ",
            "ffffffffffffffffff",
        });
    }

    fn draw(self: *const Grid, win: vaxis.Window, palette: *const Palette) void {
        const glyphs = [_][]const u8{ " ", "▘", "▝", "▀", "▖", "▌", "▞", "▛", "▗", "▚", "▐", "▜", "▄", "▙", "▟", "█" };
        for (0..rows) |y| {
            for (0..cols) |x| {
                const top = self.pixels[y * 2][x * 2 ..][0..2];
                const bottom = self.pixels[y * 2 + 1][x * 2 ..][0..2];
                const parts = top.* ++ bottom.*;
                var fg: Kind = .empty;
                var bg: Kind = .empty;
                for (parts) |k| {
                    if (@backingInt(k) > @backingInt(fg)) fg = k;
                }
                if (fg == .empty) continue;

                var mask: u4 = 0;
                for (parts, 0..) |k, bit| {
                    if (k == fg) {
                        mask |= @as(u4, 1) << @intCast(bit);
                    } else if (@backingInt(k) > @backingInt(bg)) bg = k;
                }

                win.writeCell(@intCast(x), @intCast(y), .{
                    .char = .{ .grapheme = glyphs[mask] },
                    .style = .{ .fg = fg.color(palette), .bg = bg.color(palette) },
                });
            }
        }
    }
};

pub fn draw(win: vaxis.Window, palette: *const Palette, state: Scene, tick: u64, motion: bool) void {
    const pose = Pose.at(state, tick, motion);
    var grid: Grid = .{};
    grid.marmot(if (state == .stacking and !motion) .idle else state, pose);

    grid.layer(34, 18);
    grid.layer(34, 14);
    const top_x: usize = switch (state) {
        .stacking => if (motion) 26 + pose.shift else 34,
        .compacting => 34 - pose.shift,
        else => 34,
    };
    grid.layer(top_x, 10 - pose.lift);
    grid.draw(win, palette);

    for ([_][]const u8{ "1", "2", "3" }, 0..) |number, i| {
        const x = if (i == 2) top_x else 34;
        const y = if (i == 2) 10 - pose.lift else 18 - 4 * i;
        win.writeCell(@intCast(x / 2 + 4), @intCast(y / 2), .{
            .char = .{ .grapheme = number },
            .style = .{ .bold = true, .fg = palette.ink, .bg = palette.pastry },
        });
    }

    if (pose.overlay) |glyph| {
        const sleep = state == .sleeping;
        const x: u16 = if (sleep) @intCast(15 + pose.shift) else 17;
        const y: u16 = if (sleep) @intCast(3 - pose.shift) else 2;
        win.writeCell(x, y, .{
            .char = .{ .grapheme = glyph },
            .style = .{
                .bold = true,
                .fg = if (sleep) palette.muted else palette.on(palette.danger),
                .bg = if (sleep) palette.paper else palette.danger,
            },
        });
    }
}

test "telemetry chooses the kitchen scene with alerts taking precedence" {
    var model: Model = .{ .socket = "node" };
    var sample = Model.example();
    try std.testing.expectEqual(.sleeping, scene(&model));

    model.observe(sample, 1);
    try std.testing.expectEqual(.stacking, scene(&model));
    sample.status.in_flight = 0;
    sample.status.os_written_seq = sample.status.accepted_seq;
    sample.status.durable_seq = sample.status.accepted_seq;
    model.observe(sample, 2);
    try std.testing.expectEqual(.stacking, scene(&model));
    model.observe(sample, 3);
    model.observe(sample, 4);
    try std.testing.expectEqual(.idle, scene(&model));

    sample.status.compaction_active = true;
    model.observe(sample, 5);
    try std.testing.expectEqual(.compacting, scene(&model));
    sample.status.pressure = .low_space;
    model.observe(sample, 6);
    try std.testing.expectEqual(.alert, scene(&model));
    model.observe(error.ConnectionClosed, 7);
    try std.testing.expectEqual(.sleeping, scene(&model));
}

test "each scene cycles through poses and motion off freezes every overlay" {
    for (std.enums.values(Scene)) |state| {
        const first = Pose.at(state, 0, true);
        var changed = false;
        for (1..90) |tick| {
            if (!std.meta.eql(first, Pose.at(state, tick, true))) changed = true;
            try std.testing.expectEqual(Pose{}, Pose.at(state, tick, false));
        }
        try std.testing.expect(changed);
    }
}
