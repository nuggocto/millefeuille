const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Storage = @import("storage.zig");
const Lab = @import("lab.zig");
const Manifest = @import("manifest.zig");
const BlockMap = @import("block_map.zig");
const Segment = @import("segment.zig");
const Checkpoint = @import("checkpoint.zig");
const Record = @import("record.zig");
const Volume = @This();

allocator: std.mem.Allocator,
lab: Lab,
manifest: Manifest,
map: BlockMap,
active: Segment,

progress: types.Frontiers,
state: enum { healthy, recovery_required },

pub fn init(allocator: std.mem.Allocator, storage: Storage, geometry: Lab.Geometry) !*Volume {
    const self = try allocator.create(Volume);
    errdefer allocator.destroy(self);
    self.allocator = allocator;

    self.lab = try Lab.init(storage, allocator, geometry);
    errdefer self.lab.close() catch {};
    self.map = try BlockMap.init(allocator, geometry.block_count);
    errdefer self.map.deinit();

    self.active = try Segment.create(&self.lab, .{ .value = 1 });
    errdefer self.active.close() catch {};
    try self.active.sync();

    self.manifest = try Manifest.create(storage, .{
        .volume_id = geometry.volume_id,
        .generation = .{ .value = 0 },
        .durable_seq = .{ .value = 0 },
        .checkpoint_id = .{ .value = 0 },
        .checkpoint_seq = .{ .value = 0 },
        .first_segment_id = self.active.id,
        .last_segment_id = self.active.id,
        .last_segment_end = 0,
        .root_digest = self.map.digest(),
    });

    self.progress = .{};
    self.state = .healthy;
    return self;
}

pub fn open(allocator: std.mem.Allocator, storage: Storage) !*Volume {
    const self = try allocator.create(Volume);
    errdefer allocator.destroy(self);
    self.allocator = allocator;

    self.lab = try Lab.open(storage);
    errdefer self.lab.close() catch {};
    self.manifest = try Manifest.open(storage, self.lab.geometry.volume_id);
    errdefer self.manifest.close() catch {};
    const record = self.manifest.record;

    self.map = try self.loadBaseline(record);
    errdefer self.map.deinit();
    var resumed = try replay(&self.lab, &self.map, record);
    errdefer if (resumed) |*segment| segment.close() catch {};

    try self.verifyMap(record);
    try self.manifest.repair();
    if (resumed) |*segment| {
        if (try storage.fileSize(segment.file) > record.last_segment_end) {
            try storage.ftruncate(segment.file, record.last_segment_end);
            try Storage.requireSync(storage.fsyncFile(segment.file));
        }
    }
    try self.removeOrphans(record);

    if (resumed == null) {
        resumed = try Segment.create(&self.lab, .{ .value = 1 });
        try resumed.?.sync();
    }

    self.active = resumed.?;
    self.progress = .{
        .accepted = record.durable_seq,
        .os_written = record.durable_seq,
        .durable = record.durable_seq,
    };
    self.state = .healthy;
    return self;
}

fn loadBaseline(self: *Volume, record: Manifest.Record) !BlockMap {
    if (record.last_segment_id.value == 0) {
        if (record.generation.value != 0 or record.durable_seq.value != 0 or
            record.checkpoint_id.value != 0 or record.last_segment_end != 0) return error.Corrupt;
    } else if (record.first_segment_id.value == 0) return error.Corrupt;

    if (record.checkpoint_id.value == 0) {
        if (record.checkpoint_seq.value != 0 or record.first_segment_id.value > 1) return error.Corrupt;
        return BlockMap.init(self.allocator, self.lab.geometry.block_count);
    }

    var map = try Checkpoint.read(self.allocator, &self.lab, record.checkpoint_id, record.checkpoint_seq);
    errdefer map.deinit();
    for (map.entries) |entry| {
        const location = entry orelse continue;
        if (location.segment_id.value >= record.first_segment_id.value) return error.Corrupt;
    }

    return map;
}

fn replay(lab: *const Lab, map: *BlockMap, record: Manifest.Record) !?Segment {
    if (record.last_segment_id.value == 0) return null;

    var through = record.checkpoint_seq;
    var id = record.first_segment_id;
    while (true) : (id.value += 1) {
        const last = id.value == record.last_segment_id.value;
        const limit = if (last) record.last_segment_end else null;
        var scanner = Segment.scan(lab, id, limit) catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
            else => return err,
        };
        errdefer scanner.close() catch {};

        const previous = through;
        while (scanner.next() catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
            else => return err,
        }) |entry| {
            if (entry.kind == .seal) break;
            if (through.value >= record.durable_seq.value or entry.sequence.value != through.value + 1)
                return error.Corrupt;

            switch (entry.kind) {
                .write => try map.put(entry.block_id, .{
                    .segment_id = id,
                    .offset = entry.offset,
                    .sequence = entry.sequence,
                }),
                .discard => try map.discard(entry.block_id),
                .seal => unreachable,
            }
            through = entry.sequence;
        }

        if (last) {
            if (through.value != record.durable_seq.value) return error.Corrupt;
            return try scanner.takeSegment(previous);
        }
        if (!scanner.sealed) return error.Corrupt;
        try scanner.close();
    }
}

fn verifyMap(self: *const Volume, record: Manifest.Record) !void {
    if (!std.mem.eql(u8, &self.map.digest(), &record.root_digest)) return error.Corrupt;

    for (self.map.entries, 0..) |entry, index| {
        const location = entry orelse continue;
        const id = location.segment_id;
        if (id.value == 0 or id.value > record.last_segment_id.value or
            location.sequence.value > record.durable_seq.value) return error.Corrupt;
        if (id.value == record.last_segment_id.value and
            location.offset + Record.write_size > record.last_segment_end) return error.Corrupt;

        if (id.value < record.first_segment_id.value) {
            var block: types.Block = undefined;
            try Segment.readBlock(&self.lab, id, location.offset, location.sequence, .{ .value = index }, &block);
        }
    }
}

fn removeOrphans(self: *Volume, record: Manifest.Record) !void {
    const storage = self.lab.storage;
    const names = try storage.listDir(self.allocator);
    defer self.allocator.free(names);

    var removed = false;
    for (names) |*name| {
        const path = name.slice();
        if (Segment.parseName(path)) |id| {
            if (id.value <= record.last_segment_id.value) continue;
        } else |_| {
            const id = Checkpoint.parseName(path) catch continue;
            if (id.value <= record.checkpoint_id.value) continue;
        }

        try self.lab.unlink(path);
        removed = true;
    }

    if (removed) try Storage.requireSync(storage.fsyncDir());
}

pub fn replayFullLog(self: *const Volume, allocator: std.mem.Allocator) !BlockMap {
    var record = self.manifest.record;
    record.checkpoint_seq.value = 0;
    record.first_segment_id.value = 1;

    var map = try BlockMap.init(allocator, self.lab.geometry.block_count);
    errdefer map.deinit();

    if (try replay(&self.lab, &map, record)) |segment| {
        var last = segment;
        try last.close();
    }

    if (!std.mem.eql(u8, &map.digest(), &record.root_digest)) return error.Corrupt;
    return map;
}

pub fn close(self: *Volume) !void {
    defer self.allocator.destroy(self);
    defer self.map.deinit();

    const segment_close = self.active.close();
    const manifest_close = self.manifest.close();
    const lab_close = self.lab.close();

    try segment_close;
    try manifest_close;
    try lab_close;
}

pub fn frontiers(self: *const Volume) types.Frontiers {
    return self.progress;
}

pub fn read(self: *const Volume, block_id: types.BlockId, out: *types.Block) !void {
    const location = try self.map.get(block_id) orelse {
        @memset(out, 0);
        return;
    };

    try Segment.readBlock(&self.lab, location.segment_id, location.offset, location.sequence, block_id, out);
}

pub fn logicalDigest(self: *const Volume) ![32]u8 {
    var hash = std.crypto.hash.Blake3.init(.{});
    var block: types.Block = undefined;
    for (0..self.map.entries.len) |index| {
        try self.read(.{ .value = index }, &block);
        hash.update(&block);
    }

    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return digest;
}

fn append(self: *Volume, block_id: types.BlockId, data: ?*const types.Block) !types.Sequence {
    if (self.state != .healthy) return error.RecoveryRequired;
    if (block_id.value >= self.map.entries.len) return error.OutOfBounds;

    const sequence = try self.progress.accept();
    errdefer self.state = .recovery_required;
    if (data) |bytes| {
        const location = try self.active.appendWrite(sequence, block_id, bytes);
        try self.map.put(block_id, location);
    } else {
        _ = try self.active.appendDiscard(sequence, block_id);
        try self.map.discard(block_id);
    }

    try self.progress.advanceWritten(sequence);
    return sequence;
}

pub fn write(self: *Volume, block_id: types.BlockId, data: *const types.Block) !types.Sequence {
    return self.append(block_id, data);
}

pub fn discard(self: *Volume, block_id: types.BlockId) !types.Sequence {
    return self.append(block_id, null);
}

fn nextRecord(self: *const Volume) !Manifest.Record {
    var record = self.manifest.record;
    if (record.generation.value == std.math.maxInt(u64)) return error.GenerationExhausted;

    record.generation.value += 1;
    record.durable_seq = self.progress.os_written;
    record.last_segment_id = self.active.id;
    record.last_segment_end = self.active.offset;
    if (record.first_segment_id.value == 0) record.first_segment_id.value = 1;
    record.root_digest = self.map.digest();
    return record;
}

pub fn flush(self: *Volume) !types.Sequence {
    if (self.state != .healthy) return error.RecoveryRequired;
    if (self.progress.os_written.value == self.progress.durable.value) return self.progress.durable;

    const record = try self.nextRecord();
    errdefer self.state = .recovery_required;
    try self.active.sync();
    try self.manifest.publish(record);
    try self.progress.advanceDurable(record.durable_seq);
    return self.progress.durable;
}

pub fn fuaWrite(self: *Volume, block_id: types.BlockId, data: *const types.Block) !types.Sequence {
    _ = try self.write(block_id, data);
    return self.flush();
}

pub fn checkpoint(self: *Volume) !types.CheckpointId {
    const through = try self.flush();
    const previous = self.manifest.record.checkpoint_id;
    if (previous.value == std.math.maxInt(u64)) return error.CheckpointIdExhausted;
    const id: types.CheckpointId = .{ .value = previous.value + 1 };

    errdefer self.state = .recovery_required;
    try self.active.rotate();
    try self.active.sync();
    try Checkpoint.write(self.allocator, &self.lab, id, through, &self.map);

    var record = try self.nextRecord();
    record.checkpoint_id = id;
    record.checkpoint_seq = through;
    record.first_segment_id = self.active.id;
    try self.manifest.publish(record);
    return id;
}

const SimStorage = @import("storage_sim.zig");
const PosixStorage = @import("storage_posix.zig");
const Reference = @import("reference.zig");

const specimen: Lab.Geometry = .{
    .volume_id = @splat(0x71),
    .block_count = 8,
    .segment_max_bytes = 2 * Record.write_size + Record.seal_size,
};
const seven: types.BlockId = .{ .value = 7 };
const other: types.BlockId = .{ .value = 2 };
const a: types.Block = @splat('A');
const b: types.Block = @splat('B');
const zero: types.Block = @splat(0);

fn runBoth(comptime exercise: anytype) !void {
    var sim = SimStorage.init(testing.allocator, 17);
    defer sim.deinit();
    try exercise(sim.storage());

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    try exercise(posix.storage());
}

fn restart(volume: *Volume) !*Volume {
    const storage = volume.lab.storage;
    try volume.close();
    if (storage.backend == .sim) storage.backend.sim.crash();
    return open(testing.allocator, storage);
}

fn expectBlock(volume: *const Volume, block_id: types.BlockId, expected: *const types.Block) !void {
    var out: types.Block = undefined;
    try volume.read(block_id, &out);
    try testing.expectEqualSlices(u8, expected, &out);
}

fn expectFullReplay(volume: *const Volume) !void {
    var full = try volume.replayFullLog(testing.allocator);
    defer full.deinit();
    try testing.expectEqualDeep(volume.map.entries, full.entries);
    try testing.expectEqual(volume.map.digest(), full.digest());
}

fn firstExperiment(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    try testing.expectError(error.VolumeLocked, open(testing.allocator, storage));
    try testing.expectEqual(0, (try volume.flush()).value);
    try testing.expectError(error.OutOfBounds, volume.write(.{ .value = 8 }, &a));

    try testing.expectEqual(1, (try volume.write(seven, &a)).value);
    try expectBlock(volume, seven, &a);
    try testing.expectEqual(1, (try volume.flush()).value);
    try testing.expectEqual(2, (try volume.write(seven, &b)).value);
    try expectBlock(volume, seven, &b);
    try testing.expectEqual(2, volume.frontiers().accepted.value);
    try testing.expectEqual(2, volume.frontiers().os_written.value);
    try testing.expectEqual(1, volume.frontiers().durable.value);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("volume close failed");
    try expectBlock(recovered, seven, &a);
    try testing.expectEqual(1, recovered.frontiers().accepted.value);
    try testing.expectEqual(1, recovered.frontiers().os_written.value);
    try testing.expectEqual(1, recovered.frontiers().durable.value);
    try testing.expectEqual(Record.write_size, try storage.fileSize(recovered.active.file));

    try testing.expectEqual(2, (try recovered.write(other, &b)).value);
    _ = try recovered.fuaWrite(seven, &b);
    try expectFullReplay(recovered);
}

test "block seven recovers A after flush and an unflushed overwrite with B" {
    try runBoth(firstExperiment);
}

fn exerciseFua(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    try expectBlock(volume, seven, &zero);
    _ = try volume.write(seven, &a);
    try testing.expectEqual(2, (try volume.fuaWrite(other, &b)).value);
    try testing.expectEqual(2, volume.frontiers().durable.value);

    const recovered = try restart(volume);
    try expectBlock(recovered, seven, &a);
    try expectBlock(recovered, other, &b);
    _ = try recovered.discard(seven);
    try expectBlock(recovered, seven, &zero);
    _ = try recovered.flush();

    const cleared = try restart(recovered);
    defer cleared.close() catch @panic("volume close failed");
    try expectBlock(cleared, seven, &zero);
    try expectBlock(cleared, other, &b);

    const location = (try cleared.map.get(other)).?;
    const file = try storage.openFile(&Segment.fileName(location.segment_id));
    try storage.writeAll(file, "x", location.offset + Record.header_size);
    try storage.closeFile(file);

    var out: types.Block = @splat(42);
    try testing.expectError(error.Corrupt, cleared.read(other, &out));
    try testing.expect(std.mem.allEqual(u8, &out, 42));
}

test "FUA persists earlier writes and only absent or discarded blocks read as zero" {
    try runBoth(exerciseFua);
}

fn exerciseRotation(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(seven, &a);
    _ = try volume.fuaWrite(other, &b);
    const committed = volume.manifest.record;
    _ = try volume.write(seven, &b);
    const orphan = Segment.fileName(volume.active.id);
    try volume.active.sync();
    try testing.expect(volume.active.id.value > committed.last_segment_id.value);

    const orphan_checkpoint = Checkpoint.fileName(.{ .value = 1 });
    try storage.closeFile(try storage.createFile(&orphan_checkpoint));
    try storage.closeFile(try storage.createFile("chk-0000000000000001.mf.tmp"));
    try storage.fsyncDir();

    const recovered = try restart(volume);
    try expectBlock(recovered, seven, &a);
    try testing.expectEqual(committed.last_segment_end, try storage.fileSize(recovered.active.file));
    try testing.expectError(error.FileNotFound, storage.statPath(&orphan));
    try testing.expectError(error.FileNotFound, storage.statPath(&orphan_checkpoint));
    _ = try storage.statPath("chk-0000000000000001.mf.tmp");

    const again = try restart(recovered);
    defer again.close() catch @panic("volume close failed");
    try testing.expectEqual(3, (try again.fuaWrite(seven, &b)).value);
    try expectFullReplay(again);
}

test "an unpublished rotation loses its seal and only canonical orphan names are removed" {
    try runBoth(exerciseRotation);
}

fn exerciseCheckpoint(storage: Storage) !void {
    var reference = try Reference.init(testing.allocator, specimen.block_count);
    defer reference.deinit();
    const volume = try init(testing.allocator, storage, specimen);

    _ = try volume.write(seven, &a);
    _ = try reference.write(seven.value, &a);
    try testing.expectEqual(1, (try volume.checkpoint()).value);
    try testing.expectEqual(reference.flush(), volume.frontiers().durable.value);

    const baseline = try restart(volume);
    try expectBlock(baseline, seven, &a);
    try expectFullReplay(baseline);
    for (0..5) |index| {
        const id: types.BlockId = .{ .value = index };
        const data: types.Block = @splat(@intCast(index + 1));
        try testing.expectEqual(try reference.write(index, &data), (try baseline.write(id, &data)).value);
    }
    _ = try reference.discard(other.value);
    _ = try baseline.discard(other);
    try testing.expectEqual(reference.flush(), (try baseline.flush()).value);
    _ = try baseline.discard(seven);
    _ = try reference.discard(seven.value);
    reference.crash();

    const recovered = try restart(baseline);
    defer recovered.close() catch @panic("volume close failed");
    try expectFullReplay(recovered);
    try testing.expectEqual(reference.logicalDigest(), try recovered.logicalDigest());
    for (0..specimen.block_count) |index| {
        try expectBlock(recovered, .{ .value = index }, &try reference.read(index));
    }
}

test "checkpoint plus rotated tail agrees with full replay and the logical reference" {
    try runBoth(exerciseCheckpoint);
}

fn exerciseDamage(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(seven, &a);
    _ = try volume.checkpoint();
    const checkpoint_id = try volume.checkpoint();
    _ = try volume.fuaWrite(other, &b);
    const last = volume.active.id;
    try volume.close();

    const checkpoint_name = Checkpoint.fileName(checkpoint_id);
    const first_name = Segment.fileName(.{ .value = 1 });
    const last_name = Segment.fileName(last);
    for ([_][:0]const u8{ &checkpoint_name, &first_name, &last_name }) |name| {
        const file = try storage.openFile(name);
        var original: [1]u8 = undefined;
        try storage.readExact(file, &original, 100);
        try storage.writeAll(file, &.{original[0] ^ 1}, 100);
        try storage.fsyncFile(file);
        try testing.expectError(error.Corrupt, open(testing.allocator, storage));

        try storage.writeAll(file, &original, 100);
        try storage.fsyncFile(file);
        try storage.closeFile(file);
        try storage.rename(name, "missing");
        try testing.expectError(error.Corrupt, open(testing.allocator, storage));
        try storage.rename("missing", name);
    }

    const valid = try open(testing.allocator, storage);
    try expectFullReplay(valid);
    try valid.close();

    const file = try storage.openFile(&last_name);
    try storage.ftruncate(file, Record.write_size - 1);
    try storage.fsyncFile(file);
    try storage.closeFile(file);
    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
}

test "missing or corrupt selected checkpoint, live older segment and committed tail fail closed" {
    try runBoth(exerciseDamage);
}

fn exerciseBadRoot(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.fuaWrite(seven, &a);
    var invalid = volume.manifest.record;
    invalid.generation.value += 1;
    invalid.root_digest[0] ^= 1;
    try volume.manifest.publish(invalid);

    try storage.writeAll(volume.manifest.file, "x", 0);
    _ = try volume.write(other, &b);
    const tail_size = volume.active.offset;
    const tail = Segment.fileName(volume.active.id);
    const orphan = Segment.fileName(.{ .value = 2 });
    try storage.closeFile(try storage.createFile(&orphan));
    try volume.close();

    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
    try testing.expectEqual(tail_size, (try storage.statPath(&tail)).size);
    _ = try storage.statPath(&orphan);

    const file = try storage.openFile("manifest.mf");
    defer storage.closeFile(file) catch @panic("manifest close failed");
    var byte: [1]u8 = undefined;
    try storage.readExact(file, &byte, 0);
    try testing.expectEqual('x', byte[0]);
}

test "root mismatch prevents manifest repair, tail truncation and orphan removal" {
    try runBoth(exerciseBadRoot);
}

test "replay rejects sequence gaps, duplicates across segments and missing intermediate seals" {
    for ([_]u64{ 1, 2, 3 }) |sequence| {
        var sim = SimStorage.init(testing.allocator, 44);
        defer sim.deinit();
        const storage = sim.storage();
        const volume = try init(testing.allocator, storage, specimen);
        _ = try volume.discard(seven);
        if (sequence == 2) {
            try volume.active.sync();
        } else {
            try volume.active.seal();
        }

        var second = try Segment.create(&volume.lab, .{ .value = 2 });
        _ = try second.appendDiscard(.{ .value = sequence }, other);
        try second.sync();

        var record = volume.manifest.record;
        record.generation.value += 1;
        record.durable_seq.value = sequence;
        record.last_segment_id = second.id;
        record.last_segment_end = second.offset;
        try volume.manifest.publish(record);
        try second.close();
        try volume.close();
        sim.crash();

        try testing.expectError(error.Corrupt, open(testing.allocator, storage));
    }
}

test "a sealed final extent rotates on the next append" {
    var sim = SimStorage.init(testing.allocator, 5);
    defer sim.deinit();
    const volume = try init(testing.allocator, sim.storage(), specimen);
    _ = try volume.write(seven, &a);
    try volume.active.seal();
    _ = try volume.flush();

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("volume close failed");
    _ = try recovered.fuaWrite(other, &b);
    try testing.expectEqual(2, recovered.active.id.value);
    try expectFullReplay(recovered);
}

fn expectBlocked(volume: *Volume) !void {
    try testing.expectError(error.RecoveryRequired, volume.write(seven, &a));
    try testing.expectError(error.RecoveryRequired, volume.discard(seven));
    try testing.expectError(error.RecoveryRequired, volume.flush());
    try testing.expectError(error.RecoveryRequired, volume.fuaWrite(seven, &b));
    try testing.expectError(error.RecoveryRequired, volume.checkpoint());
}

test "sync failures during flush, FUA, rotation and checkpoint stop admission" {
    const Case = struct {
        operation: enum { flush, fua, rotate, checkpoint },
        sync_step: u64,
    };
    for ([_]Case{
        .{ .operation = .flush, .sync_step = 1 },
        .{ .operation = .flush, .sync_step = 3 },
        .{ .operation = .fua, .sync_step = 2 },
        .{ .operation = .rotate, .sync_step = 2 },
        .{ .operation = .checkpoint, .sync_step = 2 },
        .{ .operation = .checkpoint, .sync_step = 5 },
        .{ .operation = .checkpoint, .sync_step = 6 },
        .{ .operation = .checkpoint, .sync_step = 11 },
        .{ .operation = .checkpoint, .sync_step = 12 },
        .{ .operation = .checkpoint, .sync_step = 15 },
    }) |case| {
        var sim = SimStorage.init(testing.allocator, 76);
        defer sim.deinit();
        const volume = try init(testing.allocator, sim.storage(), specimen);
        _ = try volume.fuaWrite(seven, &a);
        if (case.operation == .flush or case.operation == .rotate) _ = try volume.write(seven, &b);

        sim.fail_sync_at = sim.step + case.sync_step;
        switch (case.operation) {
            .flush => try testing.expectError(error.RecoveryRequired, volume.flush()),
            .fua => try testing.expectError(error.RecoveryRequired, volume.fuaWrite(other, &b)),
            .rotate => try testing.expectError(error.RecoveryRequired, volume.write(other, &b)),
            .checkpoint => try testing.expectError(error.RecoveryRequired, volume.checkpoint()),
        }
        try expectBlocked(volume);

        const recovered = try restart(volume);
        defer recovered.close() catch @panic("volume close failed");
        try testing.expectEqual(1, recovered.frontiers().durable.value);
        try expectBlock(recovered, seven, &a);
        try expectBlock(recovered, other, &zero);
        try expectFullReplay(recovered);
    }
}

test "every interrupted checkpoint preserves the durable prefix and permits the next checkpoint" {
    var step: u64 = 1;
    var saw_old = false;
    var saw_new = false;

    while (true) : (step += 1) {
        var sim = SimStorage.init(testing.allocator, step);
        defer sim.deinit();
        const storage = sim.storage();
        const volume = try init(testing.allocator, storage, specimen);
        _ = try volume.fuaWrite(seven, &a);
        _ = try volume.write(other, &b);

        sim.reorder_on_crash = true;
        sim.crash_at = sim.step + step;
        if (volume.checkpoint()) |_| {
            sim.crash_at = null;
            try volume.close();
            break;
        } else |err| {
            if (err != error.PowerLoss) return err;
            volume.close() catch |close_err| if (close_err != error.InvalidHandle) return close_err;
        }

        const recovered = try open(testing.allocator, storage);
        const id = recovered.manifest.record.checkpoint_id.value;
        saw_old = saw_old or id == 0;
        saw_new = saw_new or id == 1;
        try expectBlock(recovered, seven, &a);
        const durable = recovered.frontiers().durable.value;
        try testing.expect(durable == 1 or durable == 2);
        if (id == 1) try testing.expectEqual(2, durable);
        try expectBlock(recovered, other, if (durable == 1) &zero else &b);
        try expectFullReplay(recovered);

        try testing.expectEqual(id + 1, (try recovered.checkpoint()).value);
        const again = try restart(recovered);
        defer again.close() catch @panic("volume close failed");
        try expectFullReplay(again);
        try expectBlock(again, seven, &a);
    }
    try testing.expect(saw_old and saw_new);
}

test "a failed later manifest sync can leave an unacknowledged FUA committed" {
    var sim = SimStorage.init(testing.allocator, 6);
    defer sim.deinit();
    const volume = try init(testing.allocator, sim.storage(), specimen);
    _ = try volume.fuaWrite(seven, &a);

    sim.fail_sync_at = sim.step + 8;
    try testing.expectError(error.RecoveryRequired, volume.fuaWrite(other, &b));
    try expectBlocked(volume);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("volume close failed");
    try testing.expectEqual(2, recovered.frontiers().durable.value);
    try expectBlock(recovered, seven, &a);
    try expectBlock(recovered, other, &b);
}

fn openWithAllocator(allocator: std.mem.Allocator, storage: Storage) !void {
    const recovered = try open(allocator, storage);
    defer recovered.close() catch @panic("volume close failed");
    try expectBlock(recovered, seven, &a);
}

test "partial recovery releases allocations and the lock at each allocation failure" {
    var sim = SimStorage.init(testing.allocator, 75);
    defer sim.deinit();
    const storage = sim.storage();
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(seven, &a);
    _ = try volume.checkpoint();
    _ = try volume.fuaWrite(other, &b);
    try volume.close();

    try testing.checkAllAllocationFailures(testing.allocator, openWithAllocator, .{storage});
    try openWithAllocator(testing.allocator, storage);
}

test "an empty manifest without a segment starts replay at segment one after rotation" {
    var sim = SimStorage.init(testing.allocator, 12);
    defer sim.deinit();
    const storage = sim.storage();
    var lab = try Lab.init(storage, testing.allocator, specimen);
    var empty = try BlockMap.init(testing.allocator, specimen.block_count);
    defer empty.deinit();
    var manifest = try Manifest.create(storage, .{
        .volume_id = specimen.volume_id,
        .generation = .{ .value = 0 },
        .durable_seq = .{ .value = 0 },
        .checkpoint_id = .{ .value = 0 },
        .checkpoint_seq = .{ .value = 0 },
        .first_segment_id = .{ .value = 0 },
        .last_segment_id = .{ .value = 0 },
        .last_segment_end = 0,
        .root_digest = empty.digest(),
    });
    try manifest.close();
    try lab.close();

    const volume = try open(testing.allocator, storage);
    _ = try volume.write(seven, &a);
    _ = try volume.write(other, &b);
    _ = try volume.fuaWrite(other, &a);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("volume close failed");
    try expectBlock(recovered, seven, &a);
    try expectFullReplay(recovered);
}
