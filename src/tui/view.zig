const std = @import("std");
const mf = @import("millefeuille");
const vaxis = @import("vaxis");
const Palette = @import("palette.zig");
const Model = @import("model.zig");
const Mille = @import("mille.zig");
const Field = @import("particles.zig").Field;
const Window = vaxis.Window;
const Color = vaxis.Color;
const Status = mf.Protocol.Status;
const View = @This();

palette: Palette,
buffer: [4096]u8 = undefined,
used: usize = 0,

fn fmt(self: *View, comptime format: []const u8, args: anytype) []const u8 {
    const bytes = std.fmt.bufPrint(self.buffer[self.used..], format, args) catch return "…";
    self.used += bytes.len;
    return bytes;
}

fn text(win: Window, x: u16, y: u16, value: []const u8, style: vaxis.Style) void {
    if (x >= win.width or y >= win.height) return;
    _ = win.printSegment(.{ .text = value, .style = style }, .{ .col_offset = x, .row_offset = y, .wrap = .none });
}

fn label(self: *View, win: Window, x: u16, y: u16, value: []const u8, tone: Color) void {
    text(win, x, y, value, .{ .fg = tone, .bg = self.palette.paper });
}

fn pill(self: *View, win: Window, x: u16, y: u16, value: []const u8, tone: Color) void {
    text(win, x, y, value, .{ .fg = self.palette.on(tone), .bg = tone, .bold = true });
}

fn center(self: *View, win: Window, y: u16, value: []const u8, tone: Color) void {
    self.label(win, (win.width -| win.gwidth(value)) / 2, y, value, tone);
}

fn frame(self: *View, win: Window, title: []const u8) Window {
    const p = self.palette;
    const inside = win.child(.{ .border = .{ .where = .all, .style = .{ .fg = p.border, .bg = p.paper } } });
    text(win, 2, 0, title, .{ .fg = p.title, .bg = p.paper, .bold = true });
    return inside.child(.{ .x_off = 1, .width = inside.width -| 2 });
}

const Badge = struct { name: []const u8, color: Color };

fn badge(self: *View, model: *const Model) Badge {
    const p = self.palette;
    if (model.observation == .disconnected) return .{ .name = " DISCONNECTED ", .color = p.muted };

    const s = model.observation.connected.status;
    if (s.shutting_down) return .{ .name = " SHUTTING DOWN ", .color = p.warn };
    if (!s.healthy) return .{ .name = " RECOVERY REQUIRED ", .color = p.danger };
    return switch (s.pressure) {
        .low_space => .{ .name = " LOW SPACE ", .color = p.warn },
        .hard_refusal => .{ .name = " HARD REFUSAL ", .color = p.danger },
        .normal => if (s.compaction_active)
            .{ .name = " COMPACTING ", .color = p.os_written }
        else
            .{ .name = " HEALTHY ", .color = p.durable },
    };
}

fn header(self: *View, win: Window, model: *const Model) void {
    const p = self.palette;
    const status = self.badge(model);
    const full = win.width >= 37;
    text(win, 1, 0, if (full) "≡ MILLEFEUILLE" else "≡", .{ .fg = p.brand, .bg = p.paper, .bold = true });
    self.pill(win, if (full) 17 else 3, 0, status.name, status.color);

    const tally = self.fmt("poll {d}  ·  {d} ms", .{ model.poll_count, model.interval_ms });
    const right = win.width -| win.gwidth(tally) -| 1;
    if (right > 18 + status.name.len) self.label(win, right, 0, tally, p.muted);
    const path = self.fmt("{f}", .{std.zig.fmtString(model.socket)});
    const available = win.width -| 2;
    if (win.gwidth(path) > available and available > 1) {
        const limit = available - 1;
        var start: usize = 0;
        while (start < path.len and win.gwidth(path[start..]) > limit) {
            const step = std.unicode.utf8ByteSequenceLength(path[start]) catch 1;
            start = @min(path.len, start + step);
        }
        self.label(win, 1, 1, "…", p.muted);
        self.label(win, 2, 1, path[start..], p.muted);
    } else self.label(win, 1, 1, path, p.muted);
}

fn footerHeight(width: u16) u16 {
    if (width >= 51) return 1;
    if (width >= 29) return 2;
    if (width >= 21) return 3;
    return 4;
}

fn footer(self: *View, win: Window, motion: bool) void {
    const hints = [_]struct { key: []const u8, action: []const u8 }{
        .{ .key = " r ", .action = " refresh" },
        .{ .key = " m ", .action = if (motion) " motion: on" else " motion: off" },
        .{ .key = " t ", .action = if (self.palette.scheme == .dark) " dragon" else " dawn" },
        .{ .key = " q ", .action = " quit" },
    };
    var x: u16 = 1;
    var y: u16 = 0;
    for (hints) |hint| {
        if (x > 1 and x + 3 + hint.action.len > win.width) {
            x = 1;
            y += 1;
        }
        if (y >= win.height) break;
        self.pill(win, x, y, hint.key, self.palette.title);
        self.label(win, x + 3, y, hint.action, self.palette.text);
        x += @intCast(5 + hint.action.len);
    }
}

fn stage(self: *View, win: Window, model: *const Model, tick: u64) void {
    const p = &self.palette;
    const state = Mille.scene(model);
    const field = Field.sample(win.width, win.height, state, tick, model.motion);
    for (field.points[0..field.count]) |point| {
        self.label(win, point.x, point.y, point.glyph, if (state == .idle) p.border else p.os_written);
    }

    const canvas = win.child(.{
        .x_off = (win.width - Mille.cols) / 2,
        .y_off = (win.height - Mille.rows) / 2,
        .width = Mille.cols,
        .height = Mille.rows,
    });
    Mille.draw(canvas, p, state, tick, model.motion);
}

fn kitchen(self: *View, area: Window, model: *const Model, tick: u64) void {
    const p = self.palette;
    const win = self.frame(area, " Mille's Kitchen ");
    const s = model.observation.connected.status;
    const base = win.height - 4;
    self.stage(win.child(.{ .height = base - 2 }), model, tick);

    const caption = switch (Mille.scene(model)) {
        .idle => "All layers shelved",
        .stacking => "Stacking fresh layers",
        .compacting => self.fmt("Re-traying segment {d}", .{s.compaction_source_segment}),
        .alert => "Check storage health",
        .sleeping => unreachable,
    };
    self.center(win, base - 2, caption, self.badge(model).color);
    for (0..win.width) |x| self.label(win, @intCast(x), base - 1, "─", p.track);

    self.label(win, 0, base, self.fmt("{d} blocks   {Bi}", .{ s.block_count, s.block_count * mf.types.block_size }), p.title);
    self.label(win, 0, base + 1, self.fmt("Epoch {d}   Segments {d}..{d}", .{ s.write_epoch, s.first_segment_id, s.last_segment_id }), p.muted);
    self.label(win, 0, base + 2, self.fmt("Checkpoint {d}   seq {d}", .{ s.checkpoint_id, s.checkpoint_seq }), p.muted);
    self.label(win, 0, base + 3, self.fmt("In-flight {d}   Read pins {d}", .{ s.in_flight, s.read_pins }), p.muted);
}

fn fraction(value: u64, total: u64, scale: u32) u32 {
    if (total == 0) return 0;
    return @intCast(@as(u128, @min(value, total)) * scale / total);
}

fn bar(self: *View, win: Window, y: u16, value: u64, reserve: u64, total: u64, tone: Color) void {
    const p = self.palette;
    const steps = [_][]const u8{ " ", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█" };
    const width = @as(u32, win.width) * 8;
    const used = fraction(value, total, width);
    const free = width - fraction(reserve, total, width);

    for (0..win.width) |x| {
        const start = x * 8;
        const filled = @min(8, used -| start);
        const reserved = @min(8, start + 8 -| free);
        if (filled == 0 and reserved > 0) {
            text(win, @intCast(x), y, "░", .{ .fg = p.muted, .bg = p.track });
        } else {
            text(win, @intCast(x), y, steps[filled], .{ .fg = tone, .bg = p.track });
        }
    }
}

fn spark(self: *View, win: Window, y: u16, history: *const Model.History, comptime field: []const u8, tone: Color) void {
    const glyphs = [_][]const u8{ "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };
    const count = @min(win.width, Model.History.capacity);
    var peak: u64 = 1;
    for (0..count) |age| peak = @max(peak, @field(history.ago(age), field));
    for (0..count) |i| {
        const value = @field(history.ago(count - 1 - i), field);
        self.label(win, @intCast(i), y, glyphs[fraction(value, peak, 7)], if (value == 0) self.palette.track else tone);
    }
}

fn frontiers(self: *View, area: Window, model: *const Model) void {
    const win = self.frame(area, " Frontiers & Throughput ");
    const s = model.observation.connected.status;
    const p = self.palette;
    const gap = (win.height - 6) / 2;
    const tones = [_]Color{ p.accepted, p.os_written, p.durable };
    const names = [_][]const u8{ "accepted", "os_written", "durable" };
    const values = [_]u64{ s.accepted_seq, s.os_written_seq, s.durable_seq };
    const number_width = @max(4, std.fmt.count("{d}", .{s.accepted_seq}));
    const right = win.width - @as(u16, @intCast(number_width));
    const bars = win.child(.{ .x_off = 12, .width = right - 13 });
    for (names, values, tones, 0..) |name, value, tone, index| {
        const y = gap + @as(u16, @intCast(index));
        self.label(win, 0, y, name, tone);
        self.bar(bars, y, value, 0, s.accepted_seq, tone);
        const n = self.fmt("{d}", .{value});
        self.label(win, win.width - @as(u16, @intCast(n.len)), y, n, tone);
    }

    const lag = s.accepted_seq - s.durable_seq;
    const y = win.height - 3 - gap;
    self.pill(win, 0, y, self.fmt(" {d} unflushed ", .{lag}), if (lag == 0) p.durable else p.warn);
    self.label(win, 0, y + 1, "writes", p.accepted);
    self.label(win, 0, y + 2, "durable", p.durable);
    const graph = win.child(.{ .x_off = 9 });
    self.spark(graph, y + 1, &model.history, "accepted", p.accepted);
    self.spark(graph, y + 2, &model.history, "durable", p.durable);
}

fn capacity(self: *View, area: Window, s: *const Status) void {
    const win = self.frame(area, " Capacity ");
    const p = self.palette;
    const pressure = switch (s.pressure) {
        .normal => p.durable,
        .low_space => p.warn,
        .hard_refusal => p.danger,
    };

    const bounded = s.capacity_bytes != 0;
    const scale = if (bounded) s.capacity_bytes else s.used_bytes +| s.reserve_bytes;
    const y = (win.height - 4) / 2;
    const total = if (bounded) self.fmt("{Bi}", .{s.capacity_bytes}) else "unbounded";

    self.label(win, 0, y, self.fmt("{Bi:.1} / {s}", .{ s.used_bytes, total }), p.text);
    const tag = self.fmt(" {t} ", .{s.pressure});
    self.pill(win, win.width - @as(u16, @intCast(tag.len)), y, tag, pressure);
    self.bar(win, y + 1, s.used_bytes, s.reserve_bytes, scale, pressure);
    self.label(win, 0, y + 2, self.fmt("░ Reserve {Bi:.1}", .{s.reserve_bytes}), p.muted);

    if (bounded) {
        const low: u16 = @intCast(fraction(80, 100, win.width));
        const high: u16 = @intCast(fraction(90, 100, win.width));
        self.label(win, low, y + 2, "▲", p.warn);
        self.label(win, high, y + 2, "▲", p.danger);
        self.label(win, low - 1, y + 3, "80%", p.warn);
        self.label(win, high - 1, y + 3, "90%", p.danger);
        self.label(win, 0, y + 3, self.fmt("{d}% used", .{fraction(s.used_bytes, scale, 100)}), p.muted);
    } else self.label(win, 0, y + 3, "Scale: used + reserve", p.muted);
}

fn compaction(self: *View, area: Window, sample: *const Model.Sample) void {
    const win = self.frame(area, " Compaction & Snapshots ");
    const p = self.palette;
    const s = sample.status;
    const y: u16 = @min(1, (win.height - 3) / 3);
    if (s.compaction_active) {
        const progress = fraction(s.compaction_cursor, s.compaction_candidates, 100);
        self.label(win, 0, y, self.fmt("ACTIVE seg {d}: {d}/{d}  {d}%", .{
            s.compaction_source_segment, s.compaction_cursor, s.compaction_candidates, progress,
        }), p.os_written);
        self.bar(win, y + 1, s.compaction_cursor, 0, s.compaction_candidates, p.os_written);
    } else {
        self.label(win, 0, y, "IDLE", p.durable);
        self.label(win, 7, y, "No active relocation", p.muted);
    }

    const shelf = y + 2;
    const count = self.fmt("{d}/{d}", .{ sample.snapshots.count, mf.types.max_snapshots });
    self.label(win, 0, shelf, count, p.title);
    if (sample.snapshots.count == 0) self.label(win, 7, shelf, "no snapshots", p.muted);
    var x: u16 = 7;
    var row = shelf;
    for (sample.snapshots.items(), 0..) |id, i| {
        const tag = self.fmt(" #{d} ", .{id.value});
        const remaining = sample.snapshots.count - i;
        if (x + tag.len + @as(usize, if (remaining > 1) 5 else 0) > win.width) {
            if (row + 1 >= win.height) {
                self.label(win, x, row, self.fmt("+{d}", .{remaining}), p.muted);
                break;
            }
            x = 0;
            row += 1;
        }
        self.pill(win, x, row, tag, p.snapshot);
        x += @intCast(tag.len + 1);
    }
}

fn compact(self: *View, win: Window, sample: *const Model.Sample) void {
    const p = self.palette;
    const s = sample.status;
    self.label(win, 0, 0, self.fmt("accepted {d}   os_written {d}", .{ s.accepted_seq, s.os_written_seq }), p.accepted);
    self.label(win, 0, 1, self.fmt("durable {d}   unflushed {d}", .{ s.durable_seq, s.accepted_seq - s.durable_seq }), p.durable);
    const total = if (s.capacity_bytes == 0) "unbounded" else self.fmt("{Bi}", .{s.capacity_bytes});
    self.label(win, 0, 2, self.fmt("Used {Bi:.1} / {s}", .{ s.used_bytes, total }), p.text);
    self.label(win, 0, 3, self.fmt("Reserve {Bi:.1}  {t}", .{ s.reserve_bytes, s.pressure }), p.muted);
    self.label(win, 0, 4, if (s.compaction_active)
        self.fmt("ACTIVE seg {d}: {d}/{d}", .{ s.compaction_source_segment, s.compaction_cursor, s.compaction_candidates })
    else
        "Compaction IDLE", p.os_written);

    self.label(win, 0, 5, self.fmt("Snapshots {d}/16", .{sample.snapshots.count}), p.title);
    var x: u16 = 17;
    for (sample.snapshots.items()) |id| {
        const tag = self.fmt(" #{d}", .{id.value});
        self.label(win, x, 5, tag, p.snapshot);
        x += @intCast(tag.len);
    }
    self.label(win, 0, 6, self.fmt("Epoch {d}   Segments {d}..{d}", .{ s.write_epoch, s.first_segment_id, s.last_segment_id }), p.muted);
    self.label(win, 0, 7, self.fmt("Checkpoint {d}   seq {d}", .{ s.checkpoint_id, s.checkpoint_seq }), p.muted);
    self.label(win, 0, 8, self.fmt("In-flight {d}   Read pins {d}", .{ s.in_flight, s.read_pins }), p.muted);
}

pub fn draw(self: *View, win: Window, model: *const Model, tick: u64) void {
    self.used = 0;
    win.fill(.{ .style = .{ .bg = self.palette.paper } });
    if (win.width == 0 or win.height == 0) return;
    const footer_height = footerHeight(win.width);
    if (win.height < 2 + footer_height) {
        const status = self.badge(model);
        self.pill(win, 0, 0, status.name, status.color);
        return;
    }

    self.header(win, model);
    self.footer(win.child(.{ .y_off = win.height - footer_height }), model.motion);
    const body = win.child(.{ .y_off = 2, .height = win.height - 2 - footer_height });

    const sample = switch (model.observation) {
        .connected => |*value| value,
        .disconnected => |err| {
            const stage_height = body.height -| 3;
            if (stage_height >= Mille.rows and body.width >= Mille.cols)
                self.stage(body.child(.{ .height = stage_height }), model, tick);
            self.center(body, stage_height, "Waiting for node...", self.palette.title);
            self.center(body, stage_height + 1, @errorName(err), self.palette.muted);
            return;
        },
    };

    if (win.width < 42 or body.height < 19) {
        self.compact(body.child(.{ .x_off = 1 }), sample);
        return;
    }

    const wide = win.width >= 78;
    const left: u16 = if (wide) @intCast(@as(u32, win.width) * 44 / 100) else 0;
    if (wide) self.kitchen(body.child(.{ .width = left }), model, tick);
    const right = body.child(.{ .x_off = if (wide) left + 1 else 0 });
    const extra = body.height - 19;
    const first = 8 + extra / 3;
    const second = 6 + extra / 3;
    self.frontiers(right.child(.{ .height = first }), model);
    self.capacity(right.child(.{ .y_off = first, .height = second }), &sample.status);
    self.compaction(right.child(.{ .y_off = first + second }), sample);
}

fn contains(screen: *const vaxis.Screen, needle: []const u8) bool {
    var matched: usize = 0;
    for (screen.buf) |cell| {
        const glyph = cell.char.grapheme;
        if (glyph.len == 1 and glyph[0] == needle[matched]) {
            matched += 1;
            if (matched == needle.len) return true;
        } else matched = 0;
    }
    return false;
}

test "screen sizes preserve current telemetry and remove every stale readout on disconnect" {
    const testing = std.testing;
    const sizes = [_][2]u16{ .{ 100, 30 }, .{ 80, 24 }, .{ 78, 22 }, .{ 60, 24 }, .{ 42, 22 }, .{ 40, 12 }, .{ 28, 22 }, .{ 20, 5 }, .{ 1, 1 }, .{ 0, 0 } };
    for (sizes) |size| {
        for ([_]Palette.Scheme{ .dark, .light }) |scheme| {
            var screen = try vaxis.Screen.init(testing.allocator, .{ .cols = size[0], .rows = size[1], .x_pixel = 0, .y_pixel = 0 });
            defer screen.deinit(testing.allocator);
            const window: Window = .{
                .x_off = 0,
                .y_off = 0,
                .parent_x_off = 0,
                .parent_y_off = 0,
                .width = screen.width,
                .height = screen.height,
                .screen = &screen,
            };
            var view: View = .{ .palette = Palette.init(scheme, size[0] == 80) };
            var model: Model = .{ .socket = "node.sock" };
            var sample = Model.example();
            sample.status.compaction_active = true;
            sample.status.compaction_source_segment = 3;
            sample.status.compaction_cursor = 22;
            sample.status.compaction_candidates = 83;
            sample.status.capacity_bytes = 4 * 1024 * 1024;
            model.observe(sample, 1);
            view.draw(window, &model, 3);

            if (screen.width >= 40) {
                for ([_][]const u8{ "COMPACTING", "ACTIVE seg 3: 22/83", "accepted", "durable", "#7", "#19", Palette.label(scheme) }) |value|
                    try testing.expect(contains(&screen, value));
            }

            sample.status.pressure = .low_space;
            sample.status.accepted_seq = std.math.maxInt(u64);
            sample.snapshots.count = mf.types.max_snapshots;
            for (&sample.snapshots.ids, 0..) |*id, i| id.value = std.math.maxInt(u64) - 16 + i;
            model.observe(sample, 2);
            view.draw(window, &model, 11);
            if (screen.width >= 40) try testing.expect(contains(&screen, "LOW SPACE"));

            model.observe(error.ConnectionClosed, 3);
            view.draw(window, &model, 14);
            if (screen.width >= 40) {
                try testing.expect(contains(&screen, "DISCONNECTED"));
                try testing.expect(contains(&screen, "ConnectionClosed"));
            }
            for ([_][]const u8{ "ACTIVE", "accepted", "durable", "#19", "LOW SPACE" }) |value|
                try testing.expect(!contains(&screen, value));

            sample = Model.example();
            model.observe(sample, 4);
            for (0..21) |tick| view.draw(window, &model, tick);
            if (screen.width >= 40) try testing.expect(contains(&screen, "IDLE"));

            model.motion = false;
            sample.status.pressure = .hard_refusal;
            sample.status.accepted_seq += 1;
            model.observe(sample, 5);
            view.draw(window, &model, 22);
            if (screen.width >= 40) try testing.expect(contains(&screen, "HARD REFUSAL"));

            sample.status.healthy = false;
            model.observe(sample, 6);
            view.draw(window, &model, 23);
            if (screen.width >= 40) try testing.expect(contains(&screen, "RECOVERY REQUIRED"));

            sample.status.shutting_down = true;
            model.observe(sample, 7);
            view.draw(window, &model, 24);
            if (screen.width >= 40) try testing.expect(contains(&screen, "SHUTTING DOWN"));
        }
    }
}

test "fractional bars handle empty and maximum counters" {
    try std.testing.expectEqual(0, fraction(0, 0, 256));
    try std.testing.expectEqual(256, fraction(std.math.maxInt(u64), std.math.maxInt(u64), 256));
    try std.testing.expectEqual(1, fraction(1, 8, 8));
}

test {
    _ = Mille;
    _ = Field;
    _ = Palette;
}
