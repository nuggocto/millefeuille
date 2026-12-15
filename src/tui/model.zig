const std = @import("std");
const mf = @import("millefeuille");
const Model = @This();

pub const Sample = struct {
    status: mf.Protocol.Status,
    snapshots: mf.Protocol.SnapshotList,
};

pub const Buffer = [2048]u8;

pub const Delta = struct {
    accepted: u64 = 0,
    durable: u64 = 0,
};

pub const History = struct {
    pub const capacity = 64;

    samples: [capacity]Delta = @splat(.{}),
    next: usize = 0,

    fn push(self: *History, delta: Delta) void {
        self.samples[self.next] = delta;
        self.next = (self.next + 1) % capacity;
    }

    pub fn ago(self: *const History, age: usize) Delta {
        return self.samples[(self.next + capacity - 1 - age) % capacity];
    }
};

socket: []const u8,
motion: bool = true,
history: History = .{},
interval_ms: u32 = 100,
poll_count: u64 = 0,
last_updated_ms: ?i64 = null,
observation: union(enum) {
    connected: Sample,
    disconnected: anyerror,
} = .{ .disconnected = error.NoSample },

pub fn observe(self: *Model, result: anyerror!Sample, now_ms: i64) void {
    self.poll_count += 1;

    if (result) |sample| {
        if (self.observation == .connected) {
            const old = self.observation.connected.status;
            const current = sample.status;
            if (current.accepted_seq < old.accepted_seq or current.durable_seq < old.durable_seq) {
                self.history = .{};
            } else {
                self.history.push(.{
                    .accepted = current.accepted_seq - old.accepted_seq,
                    .durable = current.durable_seq - old.durable_seq,
                });
            }
        }

        self.observation = .{ .connected = sample };
        self.last_updated_ms = now_ms;
    } else |err| {
        self.history = .{};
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

const testing = std.testing;

pub fn example() Sample {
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
        "HEALTHY",     "node.sock",   "Poll 1",    "100 ms",                "16384 blocks (64MiB)", "Write epoch 8",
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

test "frontier deltas wrap, reset after a restart and never bridge a disconnect" {
    var model: Model = .{ .socket = "node.sock" };
    var sample = example();
    model.observe(sample, 0);
    for (1..History.capacity + 4) |i| {
        sample.status.accepted_seq += i;
        sample.status.os_written_seq += i;
        sample.status.durable_seq += 1;
        model.observe(sample, @intCast(i));
    }

    try testing.expectEqual(History.capacity + 3, model.history.ago(0).accepted);
    try testing.expectEqual(4, model.history.ago(History.capacity - 1).accepted);
    try testing.expectEqual(1, model.history.ago(0).durable);

    model.observe(example(), 70);
    try testing.expectEqual(Delta{}, model.history.ago(0));
    model.observe(sample, 80);
    model.observe(error.ConnectionClosed, 90);
    model.observe(sample, 100);
    try testing.expectEqual(Delta{}, model.history.ago(0));
}
