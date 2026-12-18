const std = @import("std");
const types = @import("types.zig");
const Volume = @import("volume.zig");
const Location = @import("block_map.zig").Location;
const Segment = @import("segment.zig");
const Record = @import("record.zig");
const Compaction = @This();

pub const Step = enum { copied, relocated, skipped_stale, finished };

const Candidate = struct {
    block: types.BlockId,
    expected: Location,
};

source: types.SegmentId,
candidates: []Candidate,
cursor: usize = 0,
staged: bool = false,
buffer: types.Block = undefined,
reader: Segment.BlockReader,

pub fn deinit(self: *Compaction, allocator: std.mem.Allocator) void {
    self.reader.close() catch {};
    allocator.free(self.candidates);
}

fn choose(volume: *const Volume, requested: ?types.SegmentId) !?struct { id: types.SegmentId, live: usize } {
    if (requested) |id| {
        if (id.value == 0 or id.value >= volume.active.id.value) return error.InvalidSource;
    }

    var counts: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer counts.deinit(volume.allocator);
    var iter = volume.map.iterator();
    while (iter.next()) |item| {
        const id = item.location.segment_id.value;
        if (id >= volume.active.id.value or (requested != null and id != requested.?.value)) continue;

        const entry = try counts.getOrPutValue(volume.allocator, id, 0);
        entry.value_ptr.* += 1;
    }

    var best: types.SegmentId = .{ .value = 0 };
    var dead_bytes: u64 = 0;
    var iterator = counts.iterator();
    while (iterator.next()) |entry| {
        const id: types.SegmentId = .{ .value = entry.key_ptr.* };
        const live = entry.value_ptr.*;
        if (requested != null) return .{ .id = id, .live = live };

        const stat = volume.lab.storage.statPath(&Segment.fileName(id)) catch |err| switch (err) {
            error.FileNotFound => return error.Corrupt,
            else => return err,
        };
        const retained = live * Record.write_size + Record.seal_size;
        if (stat.kind != .regular or stat.size < retained) return error.Corrupt;
        const dead = stat.size - retained;
        if (dead > dead_bytes or (dead == dead_bytes and id.value < best.value)) {
            best = id;
            dead_bytes = dead;
        }
    }

    if (best.value == 0) return null;
    return .{ .id = best, .live = counts.get(best.value).? };
}

pub fn begin(volume: *const Volume, requested: ?types.SegmentId) !?Compaction {
    const source = try choose(volume, requested) orelse return null;
    const candidates = try volume.allocator.alloc(Candidate, source.live);
    errdefer volume.allocator.free(candidates);

    var scanner = try Segment.scan(&volume.lab, source.id, null);
    errdefer scanner.close() catch {};
    var count: usize = 0;
    while (scanner.next() catch |err| switch (err) {
        error.Truncated => return error.Corrupt,
        else => return err,
    }) |entry| {
        if (entry.kind != .write) continue;
        const location = try volume.map.get(entry.block_id) orelse continue;
        if (location.segment_id.value != source.id.value or location.offset != entry.offset) continue;
        if (location.sequence.value != entry.sequence.value or count >= candidates.len) return error.Corrupt;

        candidates[count] = .{ .block = entry.block_id, .expected = location };
        count += 1;
    }
    if (!scanner.sealed or count != candidates.len) return error.Corrupt;
    try scanner.close();

    return .{ .source = source.id, .candidates = candidates, .reader = .{ .lab = &volume.lab } };
}

pub fn stage(self: *Compaction, volume: *const Volume) !void {
    _ = volume;
    const candidate = self.candidates[self.cursor];
    const data = try self.reader.read(candidate.block, candidate.expected);
    self.buffer = data.*;
    self.staged = true;
}

pub fn advance(self: *Compaction) void {
    self.cursor += 1;
    self.staged = false;
}
