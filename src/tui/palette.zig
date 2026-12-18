const std = @import("std");
const vaxis = @import("vaxis");
const Palette = @This();
const Color = vaxis.Color;

pub const Scheme = Color.Scheme;
pub const Preference = enum { auto, dark, light };

scheme: Scheme,
paper: Color,
track: Color,
text: Color,
pill_fg: Color,
warn_fg: Color,
toque: Color,
fur: Color,
belly: Color,
apron: Color,
pastry: Color,
ink: Color,

brand: Color,
durable: Color,
os_written: Color,
accepted: Color,
border: Color,
title: Color,
muted: Color,
warn: Color,
danger: Color,
snapshot: Color,

const dark_rgb = build(.dark, true);
const dark_indexed = build(.dark, false);
const light_rgb = build(.light, true);
const light_indexed = build(.light, false);

pub fn init(scheme: Scheme, rgb: bool) Palette {
    return switch (scheme) {
        .dark => if (rgb) dark_rgb else dark_indexed,
        .light => if (rgb) light_rgb else light_indexed,
    };
}

fn build(comptime scheme: Scheme, comptime rgb: bool) Palette {
    return switch (scheme) {
        .dark => .{
            .scheme = .dark,
            .paper = color(0x181616, rgb),
            .track = color(0x393836, rgb),
            .text = color(0xc5c9c5, rgb),
            .pill_fg = color(0x0d0c0c, rgb),
            .warn_fg = color(0x0d0c0c, rgb),
            .toque = color(0xc5c9c5, rgb),
            .fur = color(0xb6927b, rgb),
            .belly = color(0xa6a69c, rgb),
            .apron = color(0x8a9a7b, rgb),
            .pastry = color(0xc4b28a, rgb),
            .ink = color(0x0d0c0c, rgb),

            .brand = color(0xc4b28a, rgb),
            .durable = color(0x87a987, rgb),
            .os_written = color(0xc4b28a, rgb),
            .accepted = color(0x8ba4b0, rgb),
            .border = color(0x625e5a, rgb),
            .title = color(0xc4b28a, rgb),
            .muted = color(0x9e9b93, rgb),
            .warn = color(0xc4b28a, rgb),
            .danger = color(0xc4746e, rgb),
            .snapshot = color(0xa292a3, rgb),
        },
        .light => .{
            .scheme = .light,
            .paper = color(0xfaf4ed, rgb),
            .track = color(0xdfdad9, rgb),
            .text = color(0x575279, rgb),
            .pill_fg = color(0xfffaf3, rgb),
            .warn_fg = color(0x575279, rgb),
            .toque = color(0xcecacd, rgb),
            .fur = color(0xd7827e, rgb),
            .belly = color(0xf2e9e1, rgb),
            .apron = color(0x56949f, rgb),
            .pastry = color(0xea9d34, rgb),
            .ink = color(0x575279, rgb),

            .brand = color(0xb4637a, rgb),
            .durable = color(0x286983, rgb),
            .os_written = color(0x56949f, rgb),
            .accepted = color(0x907aa9, rgb),
            .border = color(0x9893a5, rgb),
            .title = color(0x575279, rgb),
            .muted = color(0x797593, rgb),
            .warn = color(0xea9d34, rgb),
            .danger = color(0xb4637a, rgb),
            .snapshot = color(0x907aa9, rgb),
        },
    };
}

pub fn on(self: *const Palette, fill: Color) Color {
    if (Color.eql(fill, self.warn)) return self.warn_fg;
    return self.pill_fg;
}

pub fn label(scheme: Scheme) []const u8 {
    return switch (scheme) {
        .dark => "dragon",
        .light => "dawn",
    };
}

pub fn isTruecolor(colorterm: ?[]const u8) bool {
    const term = colorterm orelse return false;
    return std.ascii.eqlIgnoreCase(term, "truecolor") or std.ascii.eqlIgnoreCase(term, "24bit");
}

pub fn schemeFromEnv(colorfgbg: ?[]const u8) Scheme {
    const raw = colorfgbg orelse return .dark;
    const sep = std.mem.findScalarLast(u8, raw, ';');
    const bg_field = if (sep) |index| raw[index + 1 ..] else raw;
    const bg = std.fmt.parseUnsigned(u8, bg_field, 10) catch return .dark;
    return if (bg == 7 or (bg >= 9 and bg <= 15)) .light else .dark;
}

pub fn schemeFromRgb(rgb: [3]u8) Scheme {
    const luma: u32 = @as(u32, rgb[0]) * 299 + @as(u32, rgb[1]) * 587 + @as(u32, rgb[2]) * 114;
    return if (luma >= 128_000) .light else .dark;
}

pub fn parsePreference(raw: []const u8) !Preference {
    if (std.mem.eql(u8, raw, "auto")) return .auto;
    if (std.mem.eql(u8, raw, "dark")) return .dark;
    if (std.mem.eql(u8, raw, "light")) return .light;
    return error.InvalidTheme;
}

fn color(comptime hex: u24, comptime rgb: bool) Color {
    @setEvalBranchQuota(100_000);
    const target = Color.rgbFromUint(hex);
    if (rgb) return target;

    const cube = [_]u8{ 0, 95, 135, 175, 215, 255 };
    var nearest: u8 = 16;
    var best: i32 = std.math.maxInt(i32);
    for (16..256) |i| {
        const n = i - 16;
        const candidate: [3]u8 = if (i < 232)
            .{ cube[n / 36], cube[n / 6 % 6], cube[n % 6] }
        else
            @splat(@intCast(8 + 10 * (i - 232)));

        var distance: i32 = 0;
        for (target.rgb, candidate) |a, b| {
            const delta = @as(i32, a) - b;
            distance += delta * delta;
        }
        if (distance < best) {
            nearest = @intCast(i);
            best = distance;
        }
    }
    return .{ .index = nearest };
}

test "detects dark and light terminal schemes from COLORFGBG and background RGB" {
    const testing = std.testing;
    try testing.expectEqual(.dark, schemeFromEnv(null));
    try testing.expectEqual(.dark, schemeFromEnv("15;0"));
    try testing.expectEqual(.dark, schemeFromEnv("15;default;0"));
    try testing.expectEqual(.dark, schemeFromEnv("15;8"));
    try testing.expectEqual(.light, schemeFromEnv("0;15"));
    try testing.expectEqual(.light, schemeFromEnv("0;default;7"));
    try testing.expectEqual(.dark, schemeFromEnv("bad"));

    try testing.expectEqual(.dark, schemeFromRgb(.{ 0x18, 0x16, 0x16 }));
    try testing.expectEqual(.light, schemeFromRgb(.{ 0xfa, 0xf4, 0xed }));

    const dragon = Palette.init(.dark, true);
    const dawn = Palette.init(.light, true);
    try testing.expect(Color.eql(dragon.paper, Color.rgbFromUint(0x181616)));
    try testing.expect(Color.eql(dawn.paper, Color.rgbFromUint(0xfaf4ed)));
    try testing.expect(Color.eql(dawn.on(dawn.durable), dawn.pill_fg));
    try testing.expect(Color.eql(dawn.on(dawn.warn), dawn.warn_fg));
    try testing.expect(Color.eql(dragon.on(dragon.danger), dragon.pill_fg));

    const indexed = Palette.init(.light, false);
    try testing.expect(indexed.paper == .index);
}
