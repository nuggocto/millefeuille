const std = @import("std");

pub const max_snapshots = 16;
pub const block_size = 4096;
pub const Block = [block_size]u8;
pub const default_specimen_blocks = 16 * 1024;
pub const default_specimen_segment_bytes = 1024 * 1024;

pub const VolumeId = [16]u8;
pub const WriteEpoch = struct { value: u64 };
pub const NodeId = struct { value: u64 };
pub const BlockId = struct { value: u64 };
pub const SegmentId = struct { value: u64 };
pub const Sequence = struct { value: u64 };
pub const Generation = struct { value: u64 };
pub const CheckpointId = struct { value: u64 };
pub const SnapshotId = struct { value: u64 };

pub const Frontiers = struct {
    accepted: Sequence = .{ .value = 0 },
    os_written: Sequence = .{ .value = 0 },
    durable: Sequence = .{ .value = 0 },

    fn check(self: Frontiers) void {
        std.debug.assert(self.durable.value <= self.os_written.value);
        std.debug.assert(self.os_written.value <= self.accepted.value);
    }

    pub fn accept(self: *Frontiers) !Sequence {
        if (self.accepted.value == std.math.maxInt(u64)) return error.SequenceExhausted;

        self.accepted.value += 1;
        self.check();
        return self.accepted;
    }

    pub fn advanceWritten(self: *Frontiers, through: Sequence) !void {
        if (through.value < self.os_written.value or through.value > self.accepted.value)
            return error.InvalidFrontier;

        self.os_written = through;
        self.check();
    }

    pub fn advanceDurable(self: *Frontiers, through: Sequence) !void {
        if (through.value < self.durable.value or through.value > self.os_written.value)
            return error.InvalidFrontier;

        self.durable = through;
        self.check();
    }
};

test "frontiers reject regression, premature acknowledgement and sequence wrap" {
    const testing = std.testing;
    var frontiers: Frontiers = .{};
    const first = try frontiers.accept();
    const second = try frontiers.accept();

    try testing.expectError(error.InvalidFrontier, frontiers.advanceWritten(.{ .value = 3 }));
    try frontiers.advanceWritten(first);
    try testing.expectError(error.InvalidFrontier, frontiers.advanceDurable(second));
    try frontiers.advanceWritten(second);
    try frontiers.advanceDurable(second);
    try frontiers.advanceDurable(second);
    try testing.expectError(error.InvalidFrontier, frontiers.advanceWritten(first));
    try testing.expectError(error.InvalidFrontier, frontiers.advanceDurable(first));
    try testing.expectEqual(2, frontiers.durable.value);

    frontiers.accepted.value = std.math.maxInt(u64);
    try testing.expectError(error.SequenceExhausted, frontiers.accept());
}
