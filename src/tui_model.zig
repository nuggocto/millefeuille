const std = @import("std");
const mf = @import("millefeuille");
const vaxis = @import("vaxis");
const Model = @This();

pub const Sample = struct {
    status: mf.Protocol.Status,
    snapshots: mf.Protocol.SnapshotList,
};

pub const Buffer = [2048]u8;

socket: []const u8,
interval_ms: u32 = 250,
poll_count: u64 = 0,
last_updated_ms: ?i64 = null,
observation: union(enum) {
    connected: Sample,
    disconnected: anyerror,
} = .{ .disconnected = error.NoSample },

pub fn observe(self: *Model, result: anyerror!Sample, now_ms: i64) void {
    self.poll_count += 1;

    if (result) |sample| {
        self.observation = .{ .connected = sample };
        self.last_updated_ms = now_ms;
    } else |err| {
        self.observation = .{ .disconnected = err };
    }
}

fn badge(self: *const Model) []const u8 {
    if (self.observation == .disconnected) return "DISCONNECTED";

    const status = self.observation.connected.status;
    if (status.shutting_down) return "SHUTTING DOWN";
    if (!status.healthy) return "RECOVERY REQUIRED";
    return "HEALTHY";
}

pub fn report(self: *const Model, buffer: *Buffer) ![]const u8 {
    var out = std.Io.Writer.fixed(buffer);
    try out.print("MILLEFEUILLE   [{s}]   q quit   r refresh\n", .{self.badge()});
    try out.print("  Socket {f}\n  Poll {d}   Interval {d} ms\n", .{
        std.zig.fmtString(self.socket), self.poll_count, self.interval_ms,
    });

    const sample = switch (self.observation) {
        .connected => |*sample| sample,
        .disconnected => |err| {
            try out.print("\n  Node unavailable ({s})\n", .{@errorName(err)});
            return out.buffered();
        },
    };

    const s = &sample.status;
    try out.print("\nVolume\n  {d} blocks ({Bi})   Write epoch {d}\n", .{
        s.block_count, s.block_count * mf.types.block_size, s.write_epoch,
    });
    try out.print("  In flight {d}   Read pins {d}\n", .{ s.in_flight, s.read_pins });
    try out.print("  Segments {d}..{d}   Checkpoint {d} (seq {d})\n", .{
        s.first_segment_id, s.last_segment_id, s.checkpoint_id, s.checkpoint_seq,
    });

    try out.print("\nFrontiers\n  accepted {d}   os_written {d}\n  durable {d}   unflushed {d}\n", .{
        s.accepted_seq, s.os_written_seq, s.durable_seq, s.accepted_seq - s.durable_seq,
    });

    try out.print("\nCapacity\n  Used {Bi:.2} / ", .{s.used_bytes});
    if (s.capacity_bytes == 0) {
        try out.writeAll("unbounded");
    } else {
        try out.print("{Bi}", .{s.capacity_bytes});
    }
    try out.print("\n  Reserve {Bi:.2}   Pressure {t}\n", .{ s.reserve_bytes, s.pressure });

    try out.writeAll("\nCompaction   ");
    if (s.compaction_active) {
        try out.print("ACTIVE seg {d} ({d}/{d})\n", .{
            s.compaction_source_segment, s.compaction_cursor, s.compaction_candidates,
        });
    } else {
        try out.writeAll("IDLE\n");
    }

    try out.print("Snapshots    {d}/{d}\n  IDs", .{ sample.snapshots.count, mf.types.max_snapshots });
    if (sample.snapshots.count == 0) try out.writeAll(" none");
    for (sample.snapshots.items()) |id| try out.print(" {d}", .{id.value});
    try out.writeByte('\n');

    return out.buffered();
}

pub fn draw(self: *const Model, window: vaxis.Window, buffer: *Buffer) !void {
    window.clear();
    var lines = std.mem.splitScalar(u8, try self.report(buffer), '\n');
    var row: u16 = 0;
    while (lines.next()) |line| {
        if (row >= window.height) break;

        const style: vaxis.Style = if (row == 0)
            .{ .bold = true, .reverse = true }
        else if (line.len > 0 and line[0] != ' ')
            .{ .bold = true, .fg = .{ .index = 6 } }
        else
            .{};

        const end = window.printSegment(.{ .text = line, .style = style }, .{ .row_offset = row });
        row = if (line.len > 0 and end.col == 0) end.row else end.row +| 1;
    }
}

const testing = std.testing;

fn example() Sample {
    var sample: Sample = .{
        .status = .{
            .block_count = 16384,
            .accepted_seq = 35,
            .os_written_seq = 34,
            .durable_seq = 30,
            .snapshot_count = 2,
            .used_bytes = 1048576,
            .capacity_bytes = 0,
            .reserve_bytes = 8192,
            .pressure = .normal,
            .healthy = true,
            .in_flight = 3,
            .shutting_down = false,

            .write_epoch = 8,
            .checkpoint_id = 4,
            .checkpoint_seq = 28,
            .first_segment_id = 6,
            .last_segment_id = 9,

            .compaction_active = false,
            .compaction_source_segment = 0,
            .compaction_cursor = 0,
            .compaction_candidates = 0,
            .read_pins = 2,
        },
        .snapshots = .{ .count = 2 },
    };
    sample.snapshots.ids[0].value = 7;
    sample.snapshots.ids[1].value = 19;
    return sample;
}

fn expectText(text: []const u8, fragments: []const []const u8) !void {
    for (fragments) |fragment| try testing.expect(std.mem.find(u8, text, fragment) != null);
}

test "reports the last complete observation and recovers after a disconnect" {
    var model: Model = .{ .socket = "node.sock" };
    var sample = example();
    var buffer: Buffer = undefined;
    model.observe(sample, 120);
    try expectText(try model.report(&buffer), &.{
        "HEALTHY",     "node.sock",   "Poll 1",    "250 ms",                "16384 blocks (64MiB)", "Write epoch 8",
        "In flight 3", "Read pins 2", "6..9",      "Checkpoint 4 (seq 28)", "accepted 35",          "os_written 34",
        "durable 30",  "unflushed 5", "unbounded", "normal",                "IDLE",                 "2/16",
        "IDs 7 19",
    });

    model.observe(error.OutcomeUnknown, 620);
    const disconnected = try model.report(&buffer);
    try expectText(disconnected, &.{ "DISCONNECTED", "OutcomeUnknown" });
    try testing.expect(std.mem.find(u8, disconnected, "HEALTHY") == null);
    try testing.expectEqual(120, model.last_updated_ms.?);

    sample.status.healthy = false;
    sample.status.pressure = .hard_refusal;
    sample.status.capacity_bytes = 2097152;
    model.observe(sample, 740);
    try expectText(try model.report(&buffer), &.{ "Poll 3", "RECOVERY REQUIRED", "hard_refusal", "/ 2MiB" });
    try testing.expectEqual(740, model.last_updated_ms.?);

    sample.status.shutting_down = true;
    model.observe(sample, 900);
    try expectText(try model.report(&buffer), &.{"SHUTTING DOWN"});
}

test "terminal cells show compaction progress and clear stale content on disconnect" {
    var screen = try vaxis.Screen.init(testing.allocator, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const window: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = &screen,
    };

    var model: Model = .{ .socket = "node.sock" };
    var sample = example();
    sample.status.compaction_active = true;
    sample.status.compaction_source_segment = 3;
    sample.status.compaction_cursor = 22;
    sample.status.compaction_candidates = 83;
    sample.status.pressure = .low_space;
    model.observe(sample, 1);

    var buffer: Buffer = undefined;
    var cells: [80 * 24]u8 = undefined;
    try model.draw(window, &buffer);
    for (screen.buf, &cells) |cell, *byte| byte.* = cell.char.grapheme[0];
    try expectText(&cells, &.{ "ACTIVE seg 3 (22/83)", "low_space", "IDs 7 19" });

    model.observe(error.ConnectionClosed, 2);
    try model.draw(window, &buffer);
    for (screen.buf, &cells) |cell, *byte| byte.* = cell.char.grapheme[0];
    try expectText(&cells, &.{"DISCONNECTED"});
    try testing.expect(std.mem.find(u8, &cells, "ACTIVE") == null);
}
