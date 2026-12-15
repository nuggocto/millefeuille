const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Reference = @This();

pub const Block = types.Block;

const Snapshot = struct {
    id: types.SnapshotId,
    blocks: []Block,
};

const zero: Block = @splat(0);

allocator: std.mem.Allocator,
visible: []Block,
durable: []Block,

snapshots: [types.max_snapshots]Snapshot = undefined,
snapshot_count: usize = 0,
last_snapshot_id: types.SnapshotId = .{ .value = 0 },

accepted_seq: u64 = 0,
written_seq: u64 = 0,
durable_seq: u64 = 0,

pub fn init(allocator: std.mem.Allocator, block_count: usize) !Reference {
    const visible = try allocator.alloc(Block, block_count);
    errdefer allocator.free(visible);

    const durable = try allocator.alloc(Block, block_count);
    @memset(visible, zero);
    @memset(durable, zero);

    return .{ .allocator = allocator, .visible = visible, .durable = durable };
}

pub fn deinit(self: *Reference) void {
    for (self.snapshots[0..self.snapshot_count]) |snapshot| self.allocator.free(snapshot.blocks);
    self.allocator.free(self.visible);
    self.allocator.free(self.durable);
}

pub fn read(self: *const Reference, block: u64) !Block {
    if (block >= self.visible.len) return error.OutOfBounds;

    return self.visible[block];
}

pub fn write(self: *Reference, block: u64, data: *const Block) !u64 {
    if (block >= self.visible.len) return error.OutOfBounds;
    if (self.accepted_seq == std.math.maxInt(u64)) return error.SequenceExhausted;

    self.accepted_seq += 1;
    self.visible[block] = data.*;
    self.written_seq = self.accepted_seq;

    return self.written_seq;
}

pub fn discard(self: *Reference, block: u64) !u64 {
    return self.write(block, &zero);
}

pub fn flush(self: *Reference) u64 {
    @memcpy(self.durable, self.visible);
    self.durable_seq = self.written_seq;

    return self.durable_seq;
}

pub fn fuaWrite(self: *Reference, block: u64, data: *const Block) !u64 {
    _ = try self.write(block, data);

    return self.flush();
}

pub fn crash(self: *Reference) void {
    @memcpy(self.visible, self.durable);
    self.accepted_seq = self.durable_seq;
    self.written_seq = self.durable_seq;
}

pub fn logicalDigest(self: *const Reference) [32]u8 {
    return digest(self.visible);
}

pub fn snapshotCount(self: *const Reference) usize {
    return self.snapshot_count;
}

fn findSnapshot(self: *const Reference, id: types.SnapshotId) ?usize {
    for (self.snapshots[0..self.snapshot_count], 0..) |snapshot, i| {
        if (snapshot.id.value == id.value) return i;
    }
    return null;
}

pub fn hasSnapshot(self: *const Reference, id: types.SnapshotId) bool {
    return self.findSnapshot(id) != null;
}

pub fn createSnapshot(self: *Reference) !types.SnapshotId {
    if (self.snapshot_count == types.max_snapshots) return error.TooManySnapshots;
    if (self.last_snapshot_id.value == std.math.maxInt(u64)) return error.SnapshotIdExhausted;

    _ = self.flush();
    const blocks = try self.allocator.dupe(Block, self.durable);
    self.last_snapshot_id.value += 1;
    self.snapshots[self.snapshot_count] = .{ .id = self.last_snapshot_id, .blocks = blocks };
    self.snapshot_count += 1;
    return self.last_snapshot_id;
}

pub fn readSnapshot(self: *const Reference, id: types.SnapshotId, block: u64) !Block {
    const index = self.findSnapshot(id) orelse return error.SnapshotNotFound;
    if (block >= self.visible.len) return error.OutOfBounds;

    return self.snapshots[index].blocks[block];
}

pub fn deleteSnapshot(self: *Reference, id: types.SnapshotId) !void {
    const index = self.findSnapshot(id) orelse return error.SnapshotNotFound;
    _ = self.flush();
    self.allocator.free(self.snapshots[index].blocks);
    self.snapshot_count -= 1;
    if (index != self.snapshot_count) self.snapshots[index] = self.snapshots[self.snapshot_count];
}

pub fn snapshotLogicalDigest(self: *const Reference, id: types.SnapshotId) ![32]u8 {
    const index = self.findSnapshot(id) orelse return error.SnapshotNotFound;
    return digest(self.snapshots[index].blocks);
}

fn digest(blocks: []const Block) [32]u8 {
    var hash = std.crypto.hash.Blake3.init(.{});
    for (blocks) |*block| hash.update(block);

    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}

test "a visible overwrite disappears on crash after the first flush" {
    var model = try init(testing.allocator, 8);
    defer model.deinit();

    const a: Block = @splat('A');
    const b: Block = @splat('B');
    try testing.expectEqual(zero, try model.read(7));
    try testing.expectEqual(1, try model.write(7, &a));
    try testing.expectEqual(0, model.durable_seq);
    try testing.expectEqual(1, model.flush());

    try testing.expectEqual(2, try model.write(7, &b));
    try testing.expectEqual(b, try model.read(7));
    try testing.expectEqual(1, model.durable_seq);

    model.crash();
    try testing.expectEqual(a, try model.read(7));
    try testing.expectEqual(1, model.accepted_seq);
    try testing.expectEqual(1, model.written_seq);
    try testing.expectEqual(2, try model.write(7, &b));
}

test "FUA persists earlier blocks and discard follows the same frontier" {
    var model = try init(testing.allocator, 2);
    defer model.deinit();

    const a: Block = @splat(1);
    const b: Block = @splat(2);
    _ = try model.write(0, &a);
    try testing.expectEqual(2, try model.fuaWrite(1, &b));
    try testing.expectEqual(3, try model.discard(0));
    try testing.expectEqual(zero, try model.read(0));

    model.crash();
    try testing.expectEqual(a, try model.read(0));
    try testing.expectEqual(b, try model.read(1));

    _ = try model.discard(1);
    try testing.expectEqual(3, model.flush());
    try testing.expectEqual(3, model.flush());
    model.crash();
    try testing.expectEqual(zero, try model.read(1));
}

test "logical digest depends on ordered visible bytes and ignores history" {
    var model = try init(testing.allocator, 2);
    defer model.deinit();

    const initial = model.logicalDigest();
    const a: Block = @splat(3);
    _ = try model.write(0, &a);
    const first = model.logicalDigest();
    try testing.expect(!std.mem.eql(u8, &initial, &first));

    _ = try model.discard(0);
    _ = try model.fuaWrite(1, &a);
    try testing.expect(!std.mem.eql(u8, &first, &model.logicalDigest()));

    _ = try model.discard(1);
    try testing.expectEqual(initial, model.logicalDigest());
}

test "out of range operations leave the frontier unchanged" {
    var model = try init(testing.allocator, 1);
    defer model.deinit();

    _ = try model.write(0, &@as(Block, @splat(7)));
    try testing.expectError(error.OutOfBounds, model.read(1));
    try testing.expectError(error.OutOfBounds, model.fuaWrite(1, &zero));
    try testing.expectError(error.OutOfBounds, model.discard(std.math.maxInt(u64)));
    try testing.expectEqual(1, model.accepted_seq);

    model.crash();
    try testing.expectEqual(zero, try model.read(0));
}

test "snapshot creation and deletion flush live data while crashes preserve immutable images" {
    var model = try init(testing.allocator, 1);
    defer model.deinit();
    const a: Block = @splat('A');
    const b: Block = @splat('B');

    _ = try model.write(0, &a);
    const first = try model.createSnapshot();
    _ = try model.write(0, &b);
    const second = try model.createSnapshot();
    _ = try model.discard(0);
    model.crash();

    try testing.expectEqual(a, try model.readSnapshot(first, 0));
    try testing.expectEqual(b, try model.readSnapshot(second, 0));
    try testing.expectEqual(b, try model.read(0));

    _ = try model.discard(0);
    try model.deleteSnapshot(second);
    model.crash();
    try testing.expectEqual(zero, try model.read(0));
    try testing.expectEqual(a, try model.readSnapshot(first, 0));
    try testing.expectError(error.SnapshotNotFound, model.readSnapshot(second, 0));
    try testing.expectEqual(3, (try model.createSnapshot()).value);
}
