const std = @import("std");
const Mille = @import("mille.zig");

const Speck = struct { x: u16, y: u16, glyph: []const u8 };
pub const Field = struct {
    points: [24]Speck = undefined,
    count: usize = 0,

    pub fn sample(width: u16, height: u16, scene: Mille.Scene, tick: u64, motion: bool) Field {
        var field: Field = .{};
        if (!motion or width == 0 or height == 0 or scene == .sleeping or scene == .alert) return field;

        const busy = scene != .idle;
        const phase = tick / @as(u64, if (busy) 2 else 5);
        const area = @as(usize, width) * height;
        const count = @min(field.points.len, area / @as(usize, if (busy) 28 else 45) + 1);
        for (0..count) |i| {
            const seed = i * 1723 + 41;
            const age = phase +% seed;
            const drift = (age / 3) % 6;
            const y = (age +% (seed / 11)) % height;
            const glyphs = [_][]const u8{ "·", "•", "*", "·" };
            field.points[i] = .{
                .x = @intCast((seed + @min(drift, 6 - drift)) % width),
                .y = @intCast(if (busy) height - 1 - y else y),
                .glyph = if (busy) glyphs[age % 4] else if (age % 5 == 0) "°" else "·",
            };
        }
        field.count = count;
        return field;
    }
};

test "particles stay inside the stage and stop with motion or connection loss" {
    for ([_]u16{ 0, 1, 20, 45, 600 }) |width| {
        for (0..100) |tick| {
            const field = Field.sample(width, 12, .stacking, tick, true);
            if (width > 0) try std.testing.expect(field.count > 0);
            for (field.points[0..field.count]) |point| {
                try std.testing.expect(point.x < width and point.y < 12);
            }
        }
    }

    try std.testing.expectEqual(0, Field.sample(40, 15, .idle, 5, false).count);
    try std.testing.expectEqual(0, Field.sample(40, 15, .sleeping, 5, true).count);
    try std.testing.expectEqual(0, Field.sample(40, 0, .idle, 5, true).count);
}
