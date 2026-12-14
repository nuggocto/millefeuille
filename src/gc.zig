const std = @import("std");
const types = @import("types.zig");
const Volume = @import("volume.zig");
const Checkpoint = @import("checkpoint.zig");
const CowMap = @import("cow_map.zig");
const Segment = @import("segment.zig");
const Storage = @import("storage.zig");

const SegmentSet = std.AutoHashMapUnmanaged(u64, void);

pub const ReadPin = struct { value: u64 };

const Pin = struct {
    token: ReadPin,
    segments: SegmentSet,
    first: u64,
    last: u64,
};

fn includeMap(set: *SegmentSet, allocator: std.mem.Allocator, map: *const CowMap) !void {
    for (0..map.block_count) |index| {
        const location = try map.get(.{ .value = index }) orelse continue;
        try set.put(allocator, location.segment_id.value, {});
    }
}

fn roots(allocator: std.mem.Allocator, volume: *const Volume) !SegmentSet {
    var set: SegmentSet = .empty;
    errdefer set.deinit(allocator);
    try includeMap(&set, allocator, &volume.map);
    for (volume.snapshots[0..volume.snapshot_count]) |*snapshot| {
        try includeMap(&set, allocator, &snapshot.map);
    }
    return set;
}

pub const Pins = struct {
    active: std.ArrayList(Pin) = .empty,
    last_id: u64 = 0,

    pub fn deinit(self: *Pins, allocator: std.mem.Allocator) void {
        for (self.active.items) |*pin| pin.segments.deinit(allocator);
        self.active.deinit(allocator);
    }

    pub fn acquire(self: *Pins, volume: *const Volume) !ReadPin {
        if (self.last_id == std.math.maxInt(u64)) return error.PinIdExhausted;
        const token: ReadPin = .{ .value = self.last_id + 1 };
        var segments = try roots(volume.allocator, volume);
        errdefer segments.deinit(volume.allocator);

        try self.active.append(volume.allocator, .{
            .token = token,
            .segments = segments,
            .first = volume.manifest.record.first_segment_id.value,
            .last = volume.active.id.value,
        });
        self.last_id = token.value;
        return token;
    }

    pub fn release(self: *Pins, allocator: std.mem.Allocator, token: ReadPin) void {
        for (self.active.items, 0..) |*pin, index| {
            if (pin.token.value != token.value) continue;
            pin.segments.deinit(allocator);
            _ = self.active.swapRemove(index);
            return;
        }
    }

    fn contains(self: *const Pins, id: u64) bool {
        for (self.active.items) |*pin| {
            if ((id >= pin.first and id <= pin.last) or pin.segments.contains(id)) return true;
        }
        return false;
    }
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    reclaimable_segments: []types.SegmentId,
    reclaimable_checkpoints: []types.CheckpointId,
    reclaimable_bytes: u64,

    pub fn deinit(self: *Plan) void {
        self.allocator.free(self.reclaimable_segments);
        self.allocator.free(self.reclaimable_checkpoints);
    }
};

pub const Stats = struct {
    segments: usize,
    checkpoints: usize,
    reclaimed_bytes: u64,
};

fn earlierSegment(_: void, a: types.SegmentId, b: types.SegmentId) bool {
    return a.value < b.value;
}

fn earlierCheckpoint(_: void, a: types.CheckpointId, b: types.CheckpointId) bool {
    return a.value < b.value;
}

fn protectedRoots(volume: *const Volume, allocator: std.mem.Allocator) !SegmentSet {
    const record = volume.manifest.record;
    var protected = try roots(allocator, volume);
    errdefer protected.deinit(allocator);

    if (record.checkpoint_id.value != 0) {
        var baseline = try Checkpoint.read(allocator, &volume.lab, record.checkpoint_id, record.checkpoint_seq);
        defer baseline.map.deinit();
        try includeMap(&protected, allocator, &baseline.map);
    }
    if (volume.compaction) |*job| try protected.put(allocator, job.source.value, {});
    return protected;
}

pub fn protectedBeforeTail(volume: *const Volume, allocator: std.mem.Allocator, id: types.SegmentId) !bool {
    var protected = try protectedRoots(volume, allocator);
    defer protected.deinit(allocator);

    return protected.contains(id.value) or volume.pins.contains(id.value);
}

pub fn plan(volume: *const Volume, allocator: std.mem.Allocator) !Plan {
    const record = volume.manifest.record;
    var protected = try protectedRoots(volume, allocator);
    defer protected.deinit(allocator);

    var segments: std.ArrayList(types.SegmentId) = .empty;
    defer segments.deinit(allocator);
    var checkpoints: std.ArrayList(types.CheckpointId) = .empty;
    defer checkpoints.deinit(allocator);
    var bytes: u64 = 0;

    const storage = try volume.lab.lockedStorage();
    const names = try storage.listDir(allocator);
    defer allocator.free(names);
    for (names) |*name| {
        const path = name.slice();
        if (Storage.parseNumberedName("seg", path)) |id| {
            if (id >= record.first_segment_id.value or protected.contains(id) or volume.pins.contains(id)) continue;
            try segments.append(allocator, .{ .value = id });
        } else if (Storage.parseNumberedName("chk", path)) |id| {
            if (id >= record.checkpoint_id.value) continue;
            try checkpoints.append(allocator, .{ .value = id });
        } else continue;

        const stat = try storage.statPath(path);
        if (stat.kind != .regular) return error.UnsafePath;
        bytes = std.math.add(u64, bytes, stat.size) catch return error.FileTooBig;
    }

    std.mem.sort(types.SegmentId, segments.items, {}, earlierSegment);
    std.mem.sort(types.CheckpointId, checkpoints.items, {}, earlierCheckpoint);
    const segment_ids = try segments.toOwnedSlice(allocator);
    errdefer allocator.free(segment_ids);

    return .{
        .allocator = allocator,
        .reclaimable_segments = segment_ids,
        .reclaimable_checkpoints = try checkpoints.toOwnedSlice(allocator),
        .reclaimable_bytes = bytes,
    };
}

pub fn collect(volume: *Volume, allocator: std.mem.Allocator) !Stats {
    var pending = try plan(volume, allocator);
    defer pending.deinit();

    errdefer volume.state = .recovery_required;
    for (pending.reclaimable_segments) |id| try volume.lab.unlink(&Segment.fileName(id));
    for (pending.reclaimable_checkpoints) |id| try volume.lab.unlink(&Checkpoint.fileName(id));
    if (pending.reclaimable_segments.len != 0 or pending.reclaimable_checkpoints.len != 0)
        try Storage.requireSync(volume.lab.storage.fsyncDir());

    return .{
        .segments = pending.reclaimable_segments.len,
        .checkpoints = pending.reclaimable_checkpoints.len,
        .reclaimed_bytes = pending.reclaimable_bytes,
    };
}
