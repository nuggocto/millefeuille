const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Storage = @import("storage.zig");
const Lab = @import("lab.zig");
const Manifest = @import("manifest.zig");
const BlockMap = @import("block_map.zig");
const CowMap = @import("cow_map.zig");
const Segment = @import("segment.zig");
const Checkpoint = @import("checkpoint.zig");
const Record = @import("record.zig");
const Volume = @This();
const WriteEpoch = types.WriteEpoch;
const Capacity = @import("capacity.zig");
const Compaction = @import("compaction.zig");
const Gc = @import("gc.zig");

pub const CompactionStep = Compaction.Step;
pub const ReadPin = Gc.ReadPin;
pub const GcPlan = Gc.Plan;
pub const GcStats = Gc.Stats;
pub const CapacityStatus = Capacity.CapacityStatus;

const VerifyMode = enum { location_only, read_blocks };

const Snapshot = struct {
    descriptor: Checkpoint.Descriptor,
    map: CowMap,
};

allocator: std.mem.Allocator,
lab: Lab,
manifest: Manifest,
map: CowMap,
active: Segment,

snapshots: [types.max_snapshots]Snapshot,
snapshot_count: usize,
last_snapshot_id: types.SnapshotId,

used_bytes: u64,
backup_active: bool,
pins: Gc.Pins,
compaction: ?Compaction,

progress: types.Frontiers,
state: enum { healthy, recovery_required },

pub fn init(allocator: std.mem.Allocator, storage: Storage, geometry: Lab.Geometry) !*Volume {
    return initialize(allocator, storage, geometry, .live);
}

pub fn initRestore(
    allocator: std.mem.Allocator,
    storage: Storage,
    geometry: Lab.Geometry,
) !*Volume {
    return initialize(allocator, storage, geometry, .staged);
}

fn initialize(
    allocator: std.mem.Allocator,
    storage: Storage,
    geometry: Lab.Geometry,
    mode: Manifest.InitMode,
) !*Volume {
    const self = try allocator.create(Volume);
    errdefer allocator.destroy(self);

    self.allocator = allocator;
    self.backup_active = false;
    self.pins = .{};
    self.compaction = null;
    self.snapshot_count = 0;
    self.last_snapshot_id = .{ .value = 0 };

    self.lab = try Lab.init(storage, allocator, geometry);
    errdefer self.lab.close() catch {};

    self.map = try CowMap.init(allocator, geometry.block_count);
    errdefer self.map.deinit();

    self.active = try Segment.create(&self.lab, .{ .value = 1 });
    errdefer self.active.close() catch {};
    try self.active.sync();

    self.manifest = try Manifest.createInitial(storage, .{
        .volume_id = geometry.volume_id,
        .generation = .{ .value = 0 },
        .durable_seq = .{ .value = 0 },
        .checkpoint_id = .{ .value = 0 },
        .checkpoint_seq = .{ .value = 0 },
        .first_segment_id = self.active.id,
        .last_segment_id = self.active.id,
        .last_segment_end = 0,
        .root_digest = self.map.digest(),
    }, mode);

    self.used_bytes = if (geometry.capacity_bytes != 0) Capacity.initial_bytes else 0;
    self.progress = .{};
    self.state = .healthy;
    self.assertInvariants();
    return self;
}

pub fn open(allocator: std.mem.Allocator, storage: Storage) !*Volume {
    const self = try allocator.create(Volume);
    errdefer allocator.destroy(self);

    self.allocator = allocator;
    self.backup_active = false;
    self.pins = .{};
    self.compaction = null;
    self.snapshot_count = 0;
    self.last_snapshot_id = .{ .value = 0 };

    self.lab = try Lab.open(storage);
    errdefer self.lab.close() catch {};

    self.manifest = try Manifest.open(storage, self.lab.geometry.volume_id);
    errdefer self.manifest.close() catch {};

    const record = self.manifest.record;

    errdefer self.releaseSnapshots();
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

    self.used_bytes = if (self.lab.geometry.capacity_bytes != 0)
        (try Capacity.status(allocator, &self.lab)).used_bytes
    else
        0;
    self.active = resumed.?;
    self.progress = .{
        .accepted = record.durable_seq,
        .os_written = record.durable_seq,
        .durable = record.durable_seq,
    };
    self.state = .healthy;
    self.assertInvariants();
    return self;
}

fn assertInvariants(self: *const Volume) void {
    std.debug.assert(self.snapshot_count <= types.max_snapshots);
    std.debug.assert(self.progress.durable.value <= self.progress.os_written.value);
    std.debug.assert(self.progress.os_written.value <= self.progress.accepted.value);
    std.debug.assert(self.active.id.value >= self.manifest.record.first_segment_id.value);
}

fn releaseSnapshots(self: *Volume) void {
    for (self.snapshots[0..self.snapshot_count]) |*snapshot| snapshot.map.deinit();
}

fn catalog(self: *const Volume) Checkpoint.Catalog {
    var table: Checkpoint.Catalog = .{
        .last_snapshot_id = self.last_snapshot_id,
        .count = self.snapshot_count,
    };
    for (self.snapshots[0..self.snapshot_count], 0..) |snapshot, index| {
        table.entries[index] = snapshot.descriptor;
    }
    return table;
}

fn loadBaseline(self: *Volume, record: Manifest.Record) !CowMap {
    if (record.last_segment_id.value == 0) {
        if (record.generation.value > record.write_epoch.value) return error.Corrupt;
        if (record.durable_seq.value != 0) return error.Corrupt;
        if (record.checkpoint_id.value != 0 or record.last_segment_end != 0) return error.Corrupt;
    } else if (record.first_segment_id.value == 0) {
        return error.Corrupt;
    }

    if (record.checkpoint_id.value == 0) {
        if (record.checkpoint_seq.value != 0 or record.first_segment_id.value > 1) {
            return error.Corrupt;
        }
        return CowMap.init(self.allocator, self.lab.geometry.block_count);
    }

    var image = try Checkpoint.read(
        self.allocator,
        &self.lab,
        record.checkpoint_id,
        record.checkpoint_seq,
    );
    errdefer image.map.deinit();

    try self.verifyBaseline(&image.map, record.first_segment_id, .location_only);
    self.last_snapshot_id = image.catalog.last_snapshot_id;

    for (image.catalog.entries[0..image.catalog.count]) |descriptor| {
        var map = try Checkpoint.readSnapshot(self.allocator, &self.lab, descriptor);
        errdefer map.deinit();

        try self.verifyBaseline(&map, record.first_segment_id, .read_blocks);
        if (self.snapshot_count > 0) {
            map.shareMatchingPages(&self.snapshots[self.snapshot_count - 1].map);
        }

        self.snapshots[self.snapshot_count] = .{ .descriptor = descriptor, .map = map };
        self.snapshot_count += 1;
    }

    if (self.snapshot_count > 0) {
        image.map.shareMatchingPages(&self.snapshots[self.snapshot_count - 1].map);
    }
    return image.map;
}

fn verifyBaseline(
    self: *const Volume,
    map: *const CowMap,
    first: types.SegmentId,
    mode: VerifyMode,
) !void {
    var reader: Segment.BlockReader = .{ .lab = &self.lab };
    errdefer reader.close() catch {};

    var iter = map.iterator();
    while (iter.next()) |entry| {
        if (entry.location.segment_id.value >= first.value) return error.Corrupt;
        if (mode == .read_blocks) {
            try self.verifyRetainedBlock(&reader, entry.block_id, entry.location);
        }
    }
    try reader.close();
}

fn verifyRetainedBlock(
    self: *const Volume,
    reader: *Segment.BlockReader,
    block_id: types.BlockId,
    location: BlockMap.Location,
) !void {
    if (self.snapshot_count > 0) {
        const previous = &self.snapshots[self.snapshot_count - 1].map;
        if (try previous.get(block_id)) |verified| {
            if (std.meta.eql(location, verified)) return;
        }
    }

    _ = try reader.read(block_id, location);
}

fn replay(lab: *const Lab, map: anytype, record: Manifest.Record) !?Segment {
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
    const root_digest = self.catalog().rootDigest(self.map.digest());
    if (!std.mem.eql(u8, &root_digest, &record.root_digest)) return error.Corrupt;

    var reader: Segment.BlockReader = .{ .lab = &self.lab };
    errdefer reader.close() catch {};

    var iter = self.map.iterator();
    while (iter.next()) |entry| {
        const id = entry.location.segment_id;
        if (id.value == 0 or id.value > record.last_segment_id.value) return error.Corrupt;
        if (entry.location.sequence.value > record.durable_seq.value) return error.Corrupt;
        if (id.value == record.last_segment_id.value and
            entry.location.offset + Record.write_size > record.last_segment_end)
        {
            return error.Corrupt;
        }

        if (id.value < record.first_segment_id.value) {
            try self.verifyRetainedBlock(&reader, entry.block_id, entry.location);
        }
    }
    try reader.close();
}

fn removeOrphans(self: *Volume, record: Manifest.Record) !void {
    const storage = self.lab.storage;
    const names = try storage.listDir(self.allocator);
    defer self.allocator.free(names);

    var removed = false;
    for (names) |*name| {
        const path = name.slice();
        if (Storage.parseNumberedName("seg", path)) |segment| {
            if (segment <= record.last_segment_id.value) continue;
        } else if (Storage.parseNumberedName("chk", path)) |checkpoint_id| {
            if (checkpoint_id <= record.checkpoint_id.value) continue;
        } else if (Storage.parseNumberedName("snp", path)) |snapshot| {
            if (self.findSnapshot(.{ .value = snapshot }) != null) continue;
        } else continue;

        try self.lab.unlink(path);
        removed = true;
    }

    if (removed) try Storage.requireSync(storage.fsyncDir());
}

pub fn replayFullLog(self: *const Volume, allocator: std.mem.Allocator) !BlockMap {
    var record = self.manifest.record;
    var id: types.SegmentId = .{ .value = 1 };
    while (id.value < record.first_segment_id.value) : (id.value += 1) {
        _ = self.lab.storage.statPath(&Segment.fileName(id)) catch |err| {
            if (err != error.FileNotFound) return err;
            if (try Gc.protectedBeforeTail(self, allocator, id)) return error.Corrupt;
            return error.HistoryCompacted;
        };
    }

    record.checkpoint_seq.value = 0;
    record.first_segment_id.value = 1;

    var map = try BlockMap.init(allocator, self.lab.geometry.block_count);
    errdefer map.deinit();

    if (try replay(&self.lab, &map, record)) |segment| {
        var last = segment;
        try last.close();
    }

    const root_digest = self.catalog().rootDigest(map.digest());
    if (!std.mem.eql(u8, &root_digest, &record.root_digest)) return error.Corrupt;
    return map;
}

pub fn close(self: *Volume) !void {
    defer self.allocator.destroy(self);
    defer self.map.deinit();
    defer self.releaseSnapshots();
    defer self.pins.deinit(self.allocator);
    defer self.abortCompaction();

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

pub fn writeEpoch(self: *const Volume) WriteEpoch {
    return self.manifest.record.write_epoch;
}

pub fn adoptEpoch(self: *Volume, epoch: WriteEpoch) !void {
    if (self.state != .healthy) return error.RecoveryRequired;
    const current = self.writeEpoch();
    if (epoch.value < current.value) return error.StaleEpoch;
    if (epoch.value == current.value) return;
    if (self.progress.accepted.value != self.progress.durable.value) return error.UnflushedWrites;

    var record = try self.nextGeneration();
    record.write_epoch = epoch;
    record.requires_new_epoch = self.manifest.staged;

    errdefer self.state = .recovery_required;
    try self.manifest.publish(record);
    self.abortCompaction();
}

fn unfencedEpoch(self: *const Volume) !WriteEpoch {
    if (self.writeEpoch().value != 0) return error.EpochRequired;
    return .{ .value = 0 };
}

fn requireEpoch(self: *const Volume, epoch: WriteEpoch) !void {
    if (self.state != .healthy) return error.RecoveryRequired;
    const current = self.writeEpoch();
    if (epoch.value < current.value) return error.StaleEpoch;
    if (epoch.value > current.value) return error.EpochNotAdopted;
}

pub fn read(self: *const Volume, block_id: types.BlockId, out: *types.Block) !void {
    return self.readMap(&self.map, block_id, out);
}

pub fn readMap(
    self: *const Volume,
    map: *const CowMap,
    block_id: types.BlockId,
    out: *types.Block,
) !void {
    const location = try map.get(block_id) orelse {
        @memset(out, 0);
        return;
    };

    if (self.active.state != .closed and location.segment_id.value == self.active.id.value) {
        try Segment.readOpenBlock(&self.lab, self.active.file, location, block_id, out);
        return;
    }

    try Segment.readBlock(
        &self.lab,
        location.segment_id,
        location.offset,
        location.sequence,
        block_id,
        out,
    );
}

pub fn logicalDigest(self: *const Volume) ![32]u8 {
    return self.mapLogicalDigest(&self.map);
}

fn mapLogicalDigest(self: *const Volume, map: *const CowMap) ![32]u8 {
    var hash = std.crypto.hash.Blake3.init(.{});
    var reader: Segment.BlockReader = .{ .lab = &self.lab };
    defer reader.close() catch {};
    const zero_block: types.Block = @splat(0);

    for (0..map.block_count) |index| {
        const block_id: types.BlockId = .{ .value = index };
        const location = try map.get(block_id) orelse {
            hash.update(&zero_block);
            continue;
        };
        const is_active = self.active.state != .closed and
            location.segment_id.value == self.active.id.value;
        const data = if (is_active)
            try reader.readFromOpen(self.active.file, block_id, location)
        else
            try reader.read(block_id, location);
        hash.update(data);
    }

    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return digest;
}

pub fn capacityStatus(self: *Volume) !CapacityStatus {
    const status = try Capacity.status(self.allocator, &self.lab);
    if (self.lab.geometry.capacity_bytes != 0) self.used_bytes = status.used_bytes;
    return status;
}

fn appendGrowth(self: *const Volume, size: u64) u64 {
    const remaining = self.lab.geometry.segment_max_bytes - self.active.offset;
    if (self.active.state == .active and remaining < size + Record.seal_size) {
        return size + Record.seal_size;
    }
    return size;
}

fn append(
    self: *Volume,
    block_id: types.BlockId,
    data: ?*const types.Block,
    expected: ?BlockMap.Location,
) !types.Sequence {
    if (self.state != .healthy) return error.RecoveryRequired;
    if (block_id.value >= self.map.block_count) return error.OutOfBounds;

    const record_size: u64 = if (data != null) Record.write_size else Record.discard_size;
    const growth = self.appendGrowth(record_size);
    if (self.lab.geometry.capacity_bytes != 0) {
        const status = Capacity.limits(self.lab.geometry, self.used_bytes);
        try status.admit(growth, if (expected == null) .client else .maintenance);
    }

    const sequence = try self.progress.accept();
    errdefer self.state = .recovery_required;
    if (data) |bytes| {
        const location = try self.active.appendWrite(sequence, block_id, bytes);
        if (expected) |prior| {
            if (!try self.map.compareAndRelocate(block_id, prior, location)) {
                return error.Corrupt;
            }
        } else {
            try self.map.put(block_id, location);
        }
    } else {
        _ = try self.active.appendDiscard(sequence, block_id);
        try self.map.discard(block_id);
    }

    if (self.lab.geometry.capacity_bytes != 0) self.used_bytes += growth;
    try self.progress.advanceWritten(sequence);
    self.assertInvariants();
    return sequence;
}

pub fn write(self: *Volume, block_id: types.BlockId, data: *const types.Block) !types.Sequence {
    return self.writeWithEpoch(try self.unfencedEpoch(), block_id, data);
}

pub fn writeWithEpoch(
    self: *Volume,
    epoch: WriteEpoch,
    block_id: types.BlockId,
    data: *const types.Block,
) !types.Sequence {
    try self.requireEpoch(epoch);
    return self.append(block_id, data, null);
}

pub fn discard(self: *Volume, block_id: types.BlockId) !types.Sequence {
    return self.discardWithEpoch(try self.unfencedEpoch(), block_id);
}

pub fn discardWithEpoch(
    self: *Volume,
    epoch: WriteEpoch,
    block_id: types.BlockId,
) !types.Sequence {
    try self.requireEpoch(epoch);
    return self.append(block_id, null, null);
}

fn nextGeneration(self: *const Volume) !Manifest.Record {
    var record = self.manifest.record;
    if (record.generation.value == std.math.maxInt(u64)) return error.GenerationExhausted;

    record.generation.value += 1;
    return record;
}

fn nextRecordWithDigest(
    self: *const Volume,
    table: *const Checkpoint.Catalog,
    map_digest: [32]u8,
) !Manifest.Record {
    var record = try self.nextGeneration();
    record.durable_seq = self.progress.os_written;
    record.last_segment_id = self.active.id;
    record.last_segment_end = self.active.offset;
    if (record.first_segment_id.value == 0) record.first_segment_id.value = 1;
    record.root_digest = table.rootDigest(map_digest);
    return record;
}

fn nextRecord(self: *const Volume, table: *const Checkpoint.Catalog) !Manifest.Record {
    return self.nextRecordWithDigest(table, self.map.digest());
}

pub fn flush(self: *Volume) !types.Sequence {
    return self.flushWithEpoch(try self.unfencedEpoch());
}

pub fn flushWithEpoch(self: *Volume, epoch: WriteEpoch) !types.Sequence {
    try self.requireEpoch(epoch);
    return self.flushPending();
}

fn flushPending(self: *Volume) !types.Sequence {
    if (self.progress.os_written.value == self.progress.durable.value) {
        return self.progress.durable;
    }

    const record = try self.nextRecord(&self.catalog());
    errdefer self.state = .recovery_required;
    try self.active.sync();
    try self.manifest.publish(record);
    try self.progress.advanceDurable(record.durable_seq);
    self.assertInvariants();
    return self.progress.durable;
}

pub fn fuaWrite(self: *Volume, block_id: types.BlockId, data: *const types.Block) !types.Sequence {
    return self.fuaWriteWithEpoch(try self.unfencedEpoch(), block_id, data);
}

pub fn fuaWriteWithEpoch(
    self: *Volume,
    epoch: WriteEpoch,
    block_id: types.BlockId,
    data: *const types.Block,
) !types.Sequence {
    _ = try self.writeWithEpoch(epoch, block_id, data);
    return self.flushPending();
}

fn prepareCheckpoint(self: *Volume, snapshots: usize) !types.CheckpointId {
    if (self.state != .healthy) return error.RecoveryRequired;
    var growth: u64 = 0;
    if (self.lab.geometry.capacity_bytes != 0) {
        const status = Capacity.limits(self.lab.geometry, self.used_bytes);
        const live = self.map.memoryStats().live_blocks;
        const seal: u64 = if (self.active.state == .sealed) 0 else Record.seal_size;
        growth = seal + Checkpoint.checkpointBytes(live, snapshots);
        const creating = snapshots > self.snapshot_count;
        if (creating) growth += Checkpoint.snapshotBytes(live);
        try status.admit(growth, if (creating) .client else .maintenance);
    }

    _ = try self.flushPending();
    const previous = self.manifest.record.checkpoint_id;
    if (previous.value == std.math.maxInt(u64)) return error.CheckpointIdExhausted;

    errdefer self.state = .recovery_required;
    try self.active.rotate();
    try self.active.sync();
    self.used_bytes += growth;
    return .{ .value = previous.value + 1 };
}

fn publishCheckpointEncoded(
    self: *Volume,
    id: types.CheckpointId,
    table: *const Checkpoint.Catalog,
    encoded: CowMap.Encoded,
) !void {
    errdefer self.state = .recovery_required;
    var record = try self.nextRecordWithDigest(table, encoded.digest);
    record.checkpoint_id = id;
    record.checkpoint_seq = self.progress.durable;
    record.first_segment_id = self.active.id;

    try Checkpoint.writeEncoded(&self.lab, id, record.checkpoint_seq, encoded.bytes, table);
    try self.manifest.publish(record);
    self.assertInvariants();
}

fn publishCheckpoint(self: *Volume, id: types.CheckpointId, table: *const Checkpoint.Catalog) !void {
    errdefer self.state = .recovery_required;
    const encoded = try self.map.encodeWithDigest(self.allocator);
    defer self.allocator.free(encoded.bytes);
    try self.publishCheckpointEncoded(id, table, encoded);
}

pub fn checkpoint(self: *Volume) !types.CheckpointId {
    return self.checkpointWithEpoch(try self.unfencedEpoch());
}

pub fn checkpointWithEpoch(self: *Volume, epoch: WriteEpoch) !types.CheckpointId {
    try self.requireEpoch(epoch);
    const id = try self.prepareCheckpoint(self.snapshot_count);
    try self.publishCheckpoint(id, &self.catalog());
    return id;
}

pub fn snapshotCount(self: *const Volume) usize {
    return self.snapshot_count;
}

pub fn snapshotIds(self: *const Volume, out: []types.SnapshotId) ![]const types.SnapshotId {
    if (out.len < self.snapshot_count) return error.BufferTooSmall;
    for (self.snapshots[0..self.snapshot_count], 0..) |snapshot, index| {
        out[index] = snapshot.descriptor.id;
    }
    return out[0..self.snapshot_count];
}

fn findSnapshot(self: *const Volume, id: types.SnapshotId) ?usize {
    for (self.snapshots[0..self.snapshot_count], 0..) |snapshot, index| {
        if (snapshot.descriptor.id.value == id.value) return index;
    }
    return null;
}

pub fn readSnapshot(
    self: *const Volume,
    id: types.SnapshotId,
    block_id: types.BlockId,
    out: *types.Block,
) !void {
    const index = self.findSnapshot(id) orelse return error.SnapshotNotFound;
    return self.readMap(&self.snapshots[index].map, block_id, out);
}

pub fn snapshotLogicalDigest(self: *const Volume, id: types.SnapshotId) ![32]u8 {
    const index = self.findSnapshot(id) orelse return error.SnapshotNotFound;
    return self.mapLogicalDigest(&self.snapshots[index].map);
}

pub fn createSnapshot(self: *Volume) !types.SnapshotId {
    return self.createSnapshotWithEpoch(try self.unfencedEpoch());
}

pub fn createSnapshotWithEpoch(self: *Volume, epoch: WriteEpoch) !types.SnapshotId {
    try self.requireEpoch(epoch);
    if (self.snapshot_count == types.max_snapshots) return error.TooManySnapshots;
    if (self.last_snapshot_id.value == std.math.maxInt(u64)) return error.SnapshotIdExhausted;

    const id: types.SnapshotId = .{ .value = self.last_snapshot_id.value + 1 };
    try self.snapshotAt(id);
    return id;
}

pub fn restoreSnapshot(self: *Volume, id: types.SnapshotId) !void {
    try self.requireEpoch(.{ .value = 0 });
    if (!self.manifest.staged or id.value <= self.last_snapshot_id.value) {
        return error.InvalidRestore;
    }
    if (self.snapshot_count == types.max_snapshots) return error.TooManySnapshots;
    try self.snapshotAt(id);
}

fn snapshotAt(self: *Volume, id: types.SnapshotId) !void {
    const checkpoint_id = try self.prepareCheckpoint(self.snapshot_count + 1);
    errdefer self.state = .recovery_required;

    var map = try self.map.clone(self.allocator);
    errdefer map.deinit();

    const encoded = try map.encodeWithDigest(self.allocator);
    defer self.allocator.free(encoded.bytes);

    const descriptor: Checkpoint.Descriptor = .{
        .id = id,
        .created_seq = self.progress.durable,
        .map_digest = encoded.digest,
    };
    var table = self.catalog();
    table.last_snapshot_id = id;
    table.entries[table.count] = descriptor;
    table.count += 1;

    try Checkpoint.writeSnapshotEncoded(&self.lab, id, descriptor.created_seq, encoded.bytes);
    try self.publishCheckpointEncoded(checkpoint_id, &table, encoded);

    self.snapshots[self.snapshot_count] = .{ .descriptor = descriptor, .map = map };
    self.snapshot_count += 1;
    self.last_snapshot_id = id;
    self.assertInvariants();
}

pub fn finishRestore(self: *Volume, last: types.SnapshotId, epoch: WriteEpoch) !void {
    try self.requireEpoch(.{ .value = 0 });
    if (!self.manifest.staged or last.value < self.last_snapshot_id.value) {
        return error.InvalidRestore;
    }

    const checkpoint_id = try self.prepareCheckpoint(self.snapshot_count);
    var table = self.catalog();
    table.last_snapshot_id = last;
    try self.publishCheckpoint(checkpoint_id, &table);
    self.last_snapshot_id = last;

    try self.adoptEpoch(epoch);
    errdefer self.state = .recovery_required;
    try self.manifest.finishRestore();
}

pub fn deleteSnapshot(self: *Volume, id: types.SnapshotId) !void {
    return self.deleteSnapshotWithEpoch(try self.unfencedEpoch(), id);
}

pub fn deleteSnapshotWithEpoch(self: *Volume, epoch: WriteEpoch, id: types.SnapshotId) !void {
    try self.requireEpoch(epoch);
    const index = self.findSnapshot(id) orelse return error.SnapshotNotFound;
    const checkpoint_id = try self.prepareCheckpoint(self.snapshot_count - 1);

    var table = self.catalog();
    table.count -= 1;
    for (index..table.count) |i| table.entries[i] = table.entries[i + 1];
    try self.publishCheckpoint(checkpoint_id, &table);

    const removed = if (self.lab.geometry.capacity_bytes != 0)
        Checkpoint.snapshotBytes(self.snapshots[index].map.memoryStats().live_blocks)
    else
        0;
    self.snapshots[index].map.deinit();
    self.snapshot_count -= 1;
    for (index..self.snapshot_count) |i| self.snapshots[i] = self.snapshots[i + 1];

    errdefer self.state = .recovery_required;
    try self.lab.unlink(&Checkpoint.snapshotName(id));
    self.used_bytes -|= removed;
    try Storage.requireSync(self.lab.storage.fsyncDir());
}

pub fn acquireReadPin(self: *Volume) !ReadPin {
    return self.pins.acquire(self);
}

pub fn releaseReadPin(self: *Volume, pin: ReadPin) void {
    self.pins.release(self.allocator, pin);
}

pub fn planGc(self: *const Volume, allocator: std.mem.Allocator) !GcPlan {
    return Gc.plan(self, allocator);
}

pub fn collectGarbage(self: *Volume, allocator: std.mem.Allocator) !GcStats {
    return self.collectGarbageWithEpoch(try self.unfencedEpoch(), allocator);
}

pub fn collectGarbageWithEpoch(
    self: *Volume,
    epoch: WriteEpoch,
    allocator: std.mem.Allocator,
) !GcStats {
    try self.requireEpoch(epoch);
    const stats = try Gc.collect(self, allocator);
    if (self.lab.geometry.capacity_bytes != 0) self.used_bytes -|= stats.reclaimed_bytes;
    return stats;
}

pub fn beginCompaction(self: *Volume, source: ?types.SegmentId) !bool {
    return self.beginCompactionWithEpoch(try self.unfencedEpoch(), source);
}

pub fn beginCompactionWithEpoch(
    self: *Volume,
    epoch: WriteEpoch,
    source: ?types.SegmentId,
) !bool {
    try self.requireEpoch(epoch);
    if (self.compaction != null) return error.CompactionInProgress;

    self.compaction = try Compaction.begin(self, source);
    return self.compaction != null;
}

pub fn stepCompaction(self: *Volume) !CompactionStep {
    return self.stepCompactionWithEpoch(try self.unfencedEpoch());
}

pub fn stepCompactionWithEpoch(self: *Volume, epoch: WriteEpoch) !CompactionStep {
    try self.requireEpoch(epoch);
    const job = if (self.compaction) |*active_job| active_job else return error.NoCompaction;
    if (job.cursor == job.candidates.len) {
        try job.reader.close();
        _ = try self.checkpointWithEpoch(epoch);
        self.abortCompaction();
        return .finished;
    }

    if (!job.staged) {
        try job.stage(self);
        return .copied;
    }

    const candidate = job.candidates[job.cursor];
    const current = try self.map.get(candidate.block);
    if (current == null or !std.meta.eql(current.?, candidate.expected)) {
        job.advance();
        return .skipped_stale;
    }

    _ = try self.append(candidate.block, &job.buffer, candidate.expected);
    job.advance();
    return .relocated;
}

pub fn finishCompaction(self: *Volume) !void {
    return self.finishCompactionWithEpoch(try self.unfencedEpoch());
}

pub fn finishCompactionWithEpoch(self: *Volume, epoch: WriteEpoch) !void {
    while (try self.stepCompactionWithEpoch(epoch) != .finished) {}
}

pub fn abortCompaction(self: *Volume) void {
    if (self.compaction) |*job| job.deinit(self.allocator);
    self.compaction = null;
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

const test_storage = @import("test_storage.zig");
const restart = test_storage.restart;

fn expectBlock(volume: *const Volume, block_id: types.BlockId, expected: *const types.Block) !void {
    var out: types.Block = undefined;
    try volume.read(block_id, &out);
    try testing.expectEqualSlices(u8, expected, &out);
}

fn expectFullReplay(volume: *const Volume) !void {
    var full = try volume.replayFullLog(testing.allocator);
    defer full.deinit();
    for (full.entries, 0..) |entry, index| {
        try testing.expectEqual(entry, try volume.map.get(.{ .value = index }));
    }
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
    try test_storage.runBoth(17, firstExperiment);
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
    try test_storage.runBoth(17, exerciseFua);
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
    try test_storage.runBoth(17, exerciseRotation);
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
    try test_storage.runBoth(17, exerciseCheckpoint);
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
    try test_storage.runBoth(17, exerciseDamage);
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
    try test_storage.runBoth(17, exerciseBadRoot);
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
    try testing.expectError(error.RecoveryRequired, volume.beginCompaction(null));
    try testing.expectError(error.RecoveryRequired, volume.stepCompaction());
    try testing.expectError(error.RecoveryRequired, volume.finishCompaction());
    try testing.expectError(error.RecoveryRequired, volume.collectGarbage(testing.allocator));
    try testing.expectError(error.RecoveryRequired, volume.createSnapshot());
    try testing.expectError(error.RecoveryRequired, volume.deleteSnapshot(.{ .value = 1 }));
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

    const initial = try open(testing.allocator, storage);
    const epoch: WriteEpoch = .{ .value = 1 };
    try initial.adoptEpoch(epoch);
    const volume = try restart(initial);
    try testing.expectEqual(epoch, volume.writeEpoch());
    _ = try volume.writeWithEpoch(epoch, seven, &a);
    _ = try volume.writeWithEpoch(epoch, other, &b);
    _ = try volume.fuaWriteWithEpoch(epoch, other, &a);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("volume close failed");
    try expectBlock(recovered, seven, &a);
    try expectFullReplay(recovered);
}

fn expectSnapshotBlock(
    volume: *const Volume,
    id: types.SnapshotId,
    block: types.BlockId,
    expected: *const types.Block,
) !void {
    var out: types.Block = undefined;
    try volume.readSnapshot(id, block, &out);
    try testing.expectEqualSlices(u8, expected, &out);
}

fn exercisePartialSnapshot(storage: Storage) !void {
    var geometry = specimen;
    geometry.block_count = CowMap.page_blocks + 1;
    geometry.segment_max_bytes = types.default_specimen_segment_bytes;
    const distant: types.BlockId = .{ .value = CowMap.page_blocks };
    var reference = try Reference.init(testing.allocator, geometry.block_count);
    defer reference.deinit();
    const volume = try init(testing.allocator, storage, geometry);
    _ = try volume.write(seven, &a);
    _ = try reference.write(seven.value, &a);
    _ = try volume.write(distant, &b);
    _ = try reference.write(distant.value, &b);

    const id = try volume.createSnapshot();
    try testing.expectEqual(try reference.createSnapshot(), id);
    try testing.expectEqual(reference.durable_seq, volume.frontiers().durable.value);
    try testing.expectEqual(2, volume.active.id.value);
    try testing.expectEqual(0, volume.active.offset);
    try testing.expect(volume.active.directory_synced);
    try testing.expectEqual(2, volume.map.memoryStats().shared_pages);
    try testing.expectEqual(0, volume.map.memoryStats().unique_pages);
    try testing.expectError(error.BufferTooSmall, volume.snapshotIds(&.{}));

    var scanner = try Segment.scan(&volume.lab, .{ .value = 1 }, null);
    while (try scanner.next()) |_| {}
    try testing.expect(scanner.sealed);
    try scanner.close();

    _ = try volume.write(seven, &b);
    _ = try reference.write(seven.value, &b);
    try testing.expectEqual(1, volume.map.memoryStats().unique_pages);
    try testing.expectEqual(1, volume.map.memoryStats().shared_pages);
    try expectBlock(volume, seven, &try reference.read(seven.value));
    try expectSnapshotBlock(volume, id, seven, &try reference.readSnapshot(id, seven.value));
    try expectSnapshotBlock(volume, id, other, &zero);
    var out: types.Block = undefined;
    try testing.expectError(error.OutOfBounds, volume.readSnapshot(id, .{ .value = geometry.block_count }, &out));
    try testing.expectError(error.OutOfBounds, reference.readSnapshot(id, geometry.block_count));

    _ = try volume.flush();
    _ = reference.flush();
    _ = try volume.discard(distant);
    _ = try reference.discard(distant.value);
    reference.crash();
    const recovered = try restart(volume);
    defer recovered.close() catch @panic("volume close failed");
    try testing.expectEqual(1, recovered.map.memoryStats().shared_pages);
    try testing.expectEqual(1, recovered.map.memoryStats().unique_pages);
    try testing.expectEqual(reference.logicalDigest(), try recovered.logicalDigest());
    try testing.expectEqual(try reference.snapshotLogicalDigest(id), try recovered.snapshotLogicalDigest(id));
    try expectFullReplay(recovered);

    _ = try recovered.discard(seven);
    _ = try reference.discard(seven.value);
    _ = try recovered.checkpoint();
    _ = reference.flush();
    try expectBlock(recovered, seven, &zero);
    try expectSnapshotBlock(recovered, id, seven, &a);
    try expectFullReplay(recovered);

    try recovered.deleteSnapshot(id);
    try reference.deleteSnapshot(id);
    try testing.expectEqual(0, recovered.map.memoryStats().shared_pages);
    try testing.expectEqual(1, recovered.map.memoryStats().unique_pages);
    try testing.expectError(error.SnapshotNotFound, recovered.snapshotLogicalDigest(id));
    try testing.expectError(error.SnapshotNotFound, reference.snapshotLogicalDigest(id));
    try testing.expectError(error.FileNotFound, storage.statPath(&Checkpoint.snapshotName(id)));
}

test "partial segments seal before publication and only a changed page splits across restart" {
    try test_storage.runBoth(17, exercisePartialSnapshot);
}

fn exerciseSnapshotLimit(storage: Storage) !void {
    var reference = try Reference.init(testing.allocator, specimen.block_count);
    defer reference.deinit();
    const volume = try init(testing.allocator, storage, specimen);

    var ids: [types.max_snapshots]types.SnapshotId = undefined;
    for (&ids, 0..) |*id, index| {
        if (index == 1) {
            _ = try volume.write(seven, &a);
            _ = try reference.write(seven.value, &a);
        }
        id.* = try volume.createSnapshot();
        try testing.expectEqual(try reference.createSnapshot(), id.*);
        try testing.expectEqual(index + 1, id.value);
    }

    try testing.expectError(error.TooManySnapshots, volume.createSnapshot());
    try testing.expectError(error.TooManySnapshots, reference.createSnapshot());
    try testing.expectEqual(types.max_snapshots, volume.snapshotCount());
    const newest = ids[ids.len - 1];
    try volume.deleteSnapshot(newest);
    try reference.deleteSnapshot(newest);
    try testing.expectError(error.SnapshotNotFound, volume.deleteSnapshot(newest));
    try testing.expectError(error.SnapshotNotFound, reference.deleteSnapshot(newest));
    try testing.expect(!reference.hasSnapshot(newest));

    const recovered = try restart(volume);
    var out: types.Block = undefined;
    try testing.expectError(error.SnapshotNotFound, recovered.readSnapshot(newest, seven, &out));
    try testing.expectError(error.SnapshotNotFound, reference.readSnapshot(newest, seven.value));
    const next = try recovered.createSnapshot();
    try testing.expectEqual(try reference.createSnapshot(), next);
    try testing.expectEqual(newest.value + 1, next.value);
    try recovered.deleteSnapshot(ids[4]);
    try reference.deleteSnapshot(ids[4]);

    const again = try restart(recovered);
    defer again.close() catch @panic("volume close failed");
    var buffer: [types.max_snapshots]types.SnapshotId = undefined;
    const active = try again.snapshotIds(&buffer);
    try testing.expectEqual(reference.snapshotCount(), active.len);
    try testing.expectEqual(next, active[active.len - 1]);
    for (active, 0..) |id, i| {
        if (i > 0) try testing.expect(id.value > active[i - 1].value);
        try testing.expect(reference.hasSnapshot(id));
        try expectSnapshotBlock(again, id, seven, &try reference.readSnapshot(id, seven.value));
    }
    try expectFullReplay(again);
}

test "snapshot capacity, ordering and high-water ID survive deletion and restart" {
    try test_storage.runBoth(17, exerciseSnapshotLimit);
}

fn exerciseSnapshotDamage(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(seven, &a);
    const id = try volume.createSnapshot();
    _ = try volume.fuaWrite(seven, &b);
    _ = try volume.checkpoint();

    const older = Segment.fileName(.{ .value = 1 });
    const name = Checkpoint.snapshotName(id);
    try testing.expectEqualStrings("snp-0000000000000001.mf", &name);
    const file = try storage.openFile(&older);
    try storage.writeAll(file, "X", Record.header_size);
    try storage.fsyncFile(file);
    try expectBlock(volume, seven, &b);
    var out: types.Block = @splat(7);
    try testing.expectError(error.Corrupt, volume.readSnapshot(id, seven, &out));
    try testing.expect(std.mem.allEqual(u8, &out, 7));
    try volume.close();

    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
    try storage.writeAll(file, "A", Record.header_size);
    try storage.fsyncFile(file);
    try storage.closeFile(file);

    const snapshot = try storage.openFile(&name);
    const size = try storage.fileSize(snapshot);
    for ([_]u64{ 12, 72, size - 1 }) |offset| {
        var byte: [1]u8 = undefined;
        try storage.readExact(snapshot, &byte, offset);
        try storage.writeAll(snapshot, &.{byte[0] ^ 1}, offset);
        try storage.fsyncFile(snapshot);
        try testing.expectError(error.Corrupt, open(testing.allocator, storage));
        try storage.writeAll(snapshot, &byte, offset);
    }
    try storage.fsyncFile(snapshot);
    try storage.closeFile(snapshot);

    const valid = try open(testing.allocator, storage);
    try expectSnapshotBlock(valid, id, seven, &a);
    try valid.lab.unlink(&name);
    try storage.fsyncDir();
    try valid.close();
    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
}

test "missing snapshot, corrupt snapshot or damage to its only retained block fails closed" {
    try test_storage.runBoth(17, exerciseSnapshotDamage);
}

test "recovery checks each changed location across overlapping snapshots and the live checkpoint" {
    var sim = SimStorage.init(testing.allocator, 71);
    defer sim.deinit();
    const storage = sim.storage();
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(other, &b);
    _ = try volume.write(seven, &a);
    _ = try volume.createSnapshot();
    _ = try volume.write(seven, &b);
    const middle = (try volume.map.get(seven)).?;
    _ = try volume.createSnapshot();
    _ = try volume.write(seven, &a);
    const live = (try volume.map.get(seven)).?;
    _ = try volume.checkpoint();
    try volume.close();

    for ([_]BlockMap.Location{ middle, live }) |location| {
        const name = Segment.fileName(location.segment_id);
        try sim.corrupt(&name, location.offset + Record.header_size, 1);
        sim.crash();
        try testing.expectError(error.Corrupt, open(testing.allocator, storage));
        try sim.corrupt(&name, location.offset + Record.header_size, 1);
        sim.crash();
    }

    const recovered = try open(testing.allocator, storage);
    defer recovered.close() catch @panic("close failed");
    try expectSnapshotBlock(recovered, .{ .value = 1 }, seven, &a);
    try expectSnapshotBlock(recovered, .{ .value = 2 }, seven, &b);
    try expectBlock(recovered, seven, &a);
}

const SnapshotChange = enum {
    create,
    delete,

    fn apply(self: SnapshotChange, volume: *Volume) !void {
        switch (self) {
            .create => _ = try volume.createSnapshot(),
            .delete => try volume.deleteSnapshot(.{ .value = 1 }),
        }
    }
};

fn exerciseSnapshotFaults(change: SnapshotChange) !void {
    const id: types.SnapshotId = .{ .value = 1 };
    const name = Checkpoint.snapshotName(id);
    var steps: u64 = 0;
    var saw_old = false;
    var saw_new = false;
    var saw_orphan = false;
    var failed_syncs: usize = 0;

    for ([_]enum { crash, sync }{ .crash, .sync }) |fault| {
        var step: u64 = 1;
        while (steps == 0 or step <= steps) : (step += 1) {
            errdefer std.debug.print("{s} {s} step {d}\n", .{ @tagName(change), @tagName(fault), step });
            var sim = SimStorage.init(testing.allocator, step);
            defer sim.deinit();
            const storage = sim.storage();
            var geometry = specimen;
            geometry.segment_max_bytes = types.default_specimen_segment_bytes;
            const volume = try init(testing.allocator, storage, geometry);
            _ = try volume.fuaWrite(seven, &a);
            if (change == .delete) _ = try volume.createSnapshot();
            _ = try volume.write(other, &b);

            sim.reorder_on_crash = true;
            const start = sim.step;
            switch (fault) {
                .crash => sim.crash_at = start + step,
                .sync => sim.fail_sync_at = start + step,
            }

            if (change.apply(volume)) {
                sim.crash_at = null;
                sim.fail_sync_at = null;
                if (fault == .crash) {
                    steps = sim.step - start;
                    try testing.expectEqual(step - 1, steps);
                }
                try volume.close();
                continue;
            } else |err| {
                switch (fault) {
                    .crash => try testing.expectEqual(error.PowerLoss, err),
                    .sync => {
                        try testing.expectEqual(error.RecoveryRequired, err);
                        try expectBlocked(volume);
                        failed_syncs += 1;
                        sim.crash();
                    },
                }
                volume.close() catch |close_err| if (close_err != error.InvalidHandle) return close_err;
            }

            const file_present = if (storage.statPath(&name)) |_| true else |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };
            const recovered = try open(testing.allocator, storage);
            const present = recovered.snapshotCount() == 1;
            const committed = if (change == .create) present else !present;
            const durable = recovered.frontiers().durable.value;
            try testing.expect(durable == 1 or durable == 2);
            if (committed) try testing.expectEqual(2, durable);
            const previous: u64 = if (change == .create) 0 else 1;
            const checkpoint_id = previous + @as(u64, @intFromBool(committed));
            try testing.expectEqual(checkpoint_id, recovered.manifest.record.checkpoint_id.value);
            try expectBlock(recovered, seven, &a);
            try expectBlock(recovered, other, if (durable == 1) &zero else &b);
            try expectFullReplay(recovered);

            if (present) {
                try testing.expect(file_present);
                try expectSnapshotBlock(recovered, id, seven, &a);
                try expectSnapshotBlock(recovered, id, other, if (change == .create) &b else &zero);
            } else {
                try testing.expectEqual(0, recovered.snapshotCount());
                try testing.expectError(error.FileNotFound, storage.statPath(&name));
                try testing.expectError(error.SnapshotNotFound, recovered.snapshotLogicalDigest(id));
            }

            if (fault == .crash) {
                saw_old = saw_old or !committed;
                saw_new = saw_new or committed;
                saw_orphan = saw_orphan or (file_present and !present);
            }
            try recovered.close();
            sim.crash();
            if (!present) try testing.expectError(error.FileNotFound, storage.statPath(&name));

            const again = try open(testing.allocator, storage);
            defer again.close() catch @panic("volume close failed");
            try testing.expectEqual(@as(usize, @intFromBool(present)), again.snapshotCount());
            const next: u64 = if (change == .create and !committed) 1 else 2;
            try testing.expectEqual(next, (try again.createSnapshot()).value);
            try expectFullReplay(again);
        }
    }

    try testing.expect(saw_old and saw_new and saw_orphan);
    try testing.expect(failed_syncs > 0);
}

test "snapshot creation survives every I/O interruption and latches failed syncs" {
    try exerciseSnapshotFaults(.create);
}

test "snapshot deletion survives every I/O interruption and latches failed syncs" {
    try exerciseSnapshotFaults(.delete);
}

fn openSnapshotsWithAllocator(allocator: std.mem.Allocator, storage: Storage) !void {
    const volume = try open(allocator, storage);
    defer volume.close() catch @panic("volume close failed");

    try testing.expectEqual(2, volume.snapshotCount());
    try expectSnapshotBlock(volume, .{ .value = 1 }, seven, &a);
    try expectSnapshotBlock(volume, .{ .value = 2 }, seven, &a);
    try expectBlock(volume, seven, &b);
}

fn exerciseSnapshotAllocations(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(seven, &a);
    _ = try volume.createSnapshot();
    _ = try volume.createSnapshot();
    _ = try volume.fuaWrite(seven, &b);
    try volume.close();

    try testing.checkAllAllocationFailures(testing.allocator, openSnapshotsWithAllocator, .{storage});
    try openSnapshotsWithAllocator(testing.allocator, storage);
}

test "snapshot recovery releases shared pages and locks at every allocation failure" {
    try test_storage.runBoth(17, exerciseSnapshotAllocations);
}

fn exerciseSubstitutedRoots(storage: Storage) !void {
    const volume = try init(testing.allocator, storage, specimen);
    _ = try volume.write(seven, &a);
    const id = try volume.createSnapshot();
    const record = volume.manifest.record;
    const snapshot = Checkpoint.snapshotName(id);
    const file = Checkpoint.fileName(record.checkpoint_id);
    var table = volume.catalog();
    var empty = try CowMap.init(testing.allocator, specimen.block_count);
    defer empty.deinit();

    try storage.rename(&snapshot, "original");
    try Checkpoint.writeSnapshot(testing.allocator, &volume.lab, id, record.checkpoint_seq, &empty);
    try volume.close();
    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
    try storage.rename("original", &snapshot);

    const valid = try open(testing.allocator, storage);
    try valid.lab.unlink(&file);
    table.count = 0;
    try Checkpoint.write(testing.allocator, &valid.lab, record.checkpoint_id, record.checkpoint_seq, &valid.map, &table);
    try valid.close();

    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
    _ = try storage.statPath(&snapshot);
}

test "valid checksums cannot substitute another snapshot map or silently drop a committed root" {
    try test_storage.runBoth(17, exerciseSubstitutedRoots);
}

fn expectWrongEpoch(volume: *Volume, epoch: WriteEpoch, expected: anyerror) !void {
    const record = volume.manifest.record;
    const frontiers_before = volume.frontiers();
    const digest = volume.map.digest();

    try testing.expectError(expected, volume.writeWithEpoch(epoch, seven, &b));
    try testing.expectError(expected, volume.fuaWriteWithEpoch(epoch, seven, &b));
    try testing.expectError(expected, volume.discardWithEpoch(epoch, seven));
    try testing.expectError(expected, volume.flushWithEpoch(epoch));
    try testing.expectError(expected, volume.createSnapshotWithEpoch(epoch));
    try testing.expectError(expected, volume.deleteSnapshotWithEpoch(epoch, .{ .value = 1 }));
    try testing.expectError(expected, volume.checkpointWithEpoch(epoch));
    try testing.expectError(expected, volume.beginCompactionWithEpoch(epoch, null));
    try testing.expectError(expected, volume.stepCompactionWithEpoch(epoch));
    try testing.expectError(expected, volume.finishCompactionWithEpoch(epoch));
    try testing.expectError(expected, volume.collectGarbageWithEpoch(epoch, testing.allocator));

    try testing.expectEqualDeep(record, volume.manifest.record);
    try testing.expectEqualDeep(frontiers_before, volume.frontiers());
    try testing.expectEqual(digest, volume.map.digest());
}

fn exerciseEpochs(storage: Storage) !void {
    const old: WriteEpoch = .{ .value = 3 };
    const current: WriteEpoch = .{ .value = 5 };
    const volume = try init(testing.allocator, storage, specimen);
    try testing.expectEqual(0, volume.writeEpoch().value);
    try expectWrongEpoch(volume, old, error.EpochNotAdopted);

    _ = try volume.write(seven, &a);
    try testing.expectError(error.UnflushedWrites, volume.adoptEpoch(old));
    try testing.expectEqual(0, volume.frontiers().durable.value);
    try testing.expectEqual(0, volume.writeEpoch().value);
    _ = try volume.flush();
    var expected = volume.manifest.record;
    expected.generation.value += 1;
    expected.write_epoch = old;
    try volume.adoptEpoch(old);
    try testing.expectEqualDeep(expected, volume.manifest.record);

    _ = try volume.writeWithEpoch(old, other, &b);
    const step = if (storage.backend == .sim) storage.backend.sim.step else 0;
    try volume.adoptEpoch(old);
    try testing.expectError(error.UnflushedWrites, volume.adoptEpoch(current));
    try testing.expectError(error.EpochRequired, volume.write(seven, &b));
    try testing.expectError(error.EpochRequired, volume.fuaWrite(seven, &b));
    try testing.expectError(error.EpochRequired, volume.discard(seven));
    try testing.expectError(error.EpochRequired, volume.flush());
    try testing.expectError(error.EpochRequired, volume.createSnapshot());
    try testing.expectError(error.EpochRequired, volume.deleteSnapshot(.{ .value = 1 }));
    try testing.expectError(error.EpochRequired, volume.checkpoint());
    try testing.expectError(error.EpochRequired, volume.beginCompaction(null));
    try testing.expectError(error.EpochRequired, volume.stepCompaction());
    try testing.expectError(error.EpochRequired, volume.finishCompaction());
    try testing.expectError(error.EpochRequired, volume.collectGarbage(testing.allocator));
    if (storage.backend == .sim) try testing.expectEqual(step, storage.backend.sim.step);
    try testing.expectEqualDeep(expected, volume.manifest.record);

    const snapshot = try volume.createSnapshotWithEpoch(old);
    try testing.expectEqual(2, volume.frontiers().durable.value);
    try testing.expect(try volume.beginCompactionWithEpoch(old, .{ .value = 1 }));
    try testing.expectEqual(.copied, try volume.stepCompactionWithEpoch(old));
    expected = volume.manifest.record;
    expected.generation.value += 1;
    expected.write_epoch = current;
    try volume.adoptEpoch(current);
    try testing.expectEqualDeep(expected, volume.manifest.record);
    try testing.expectError(error.NoCompaction, volume.stepCompactionWithEpoch(current));
    try expectWrongEpoch(volume, old, error.StaleEpoch);

    const recovered = try restart(volume);
    defer recovered.close() catch @panic("close failed");
    try testing.expectEqualDeep(expected, recovered.manifest.record);
    try testing.expectEqual(current, recovered.writeEpoch());
    try testing.expectError(error.StaleEpoch, recovered.adoptEpoch(old));
    try expectWrongEpoch(recovered, old, error.StaleEpoch);
    try expectWrongEpoch(recovered, .{ .value = 6 }, error.EpochNotAdopted);
    try testing.expectError(error.EpochRequired, recovered.write(seven, &b));

    try testing.expectEqual(3, (try recovered.discardWithEpoch(current, other)).value);
    try testing.expectEqual(3, (try recovered.flushWithEpoch(current)).value);
    try testing.expectEqual(4, (try recovered.fuaWriteWithEpoch(current, seven, &b)).value);
    try expectBlock(recovered, other, &zero);
    var out: types.Block = undefined;
    try recovered.readSnapshot(snapshot, seven, &out);
    try testing.expectEqualSlices(u8, &a, &out);
    try recovered.deleteSnapshotWithEpoch(current, snapshot);
    try testing.expect(try recovered.beginCompactionWithEpoch(current, .{ .value = 2 }));
    try recovered.finishCompactionWithEpoch(current);
    _ = try recovered.collectGarbageWithEpoch(current, testing.allocator);
    try testing.expectEqual(current, recovered.writeEpoch());
    try expectBlock(recovered, seven, &b);
}

test "epoch adoption fences data snapshots and maintenance across restarts" {
    try test_storage.runBoth(17, exerciseEpochs);
}

test "a failed epoch sync blocks adoption and all mutations until recovery" {
    for (0..Manifest.slot_count) |index| {
        var sim = SimStorage.init(testing.allocator, index);
        defer sim.deinit();
        const volume = try init(testing.allocator, sim.storage(), specimen);
        const old: WriteEpoch = .{ .value = 10 };
        const next: WriteEpoch = .{ .value = 11 };
        try volume.adoptEpoch(old);
        _ = try volume.fuaWriteWithEpoch(old, seven, &a);
        sim.fail_sync_at = sim.step + 2 * index + 2;
        try testing.expectError(error.RecoveryRequired, volume.adoptEpoch(next));
        try testing.expectError(error.RecoveryRequired, volume.adoptEpoch(old));
        try expectWrongEpoch(volume, old, error.RecoveryRequired);

        const recovered = try restart(volume);
        defer recovered.close() catch @panic("close failed");
        try testing.expectEqual(if (index < 2) old else next, recovered.writeEpoch());
        try expectBlock(recovered, seven, &a);
        try recovered.adoptEpoch(next);
        try testing.expectError(error.StaleEpoch, recovered.flushWithEpoch(old));
    }
}

test "live and snapshot logical digests ignore physical locations and epoch history" {
    var sim = SimStorage.init(testing.allocator, 87);
    defer sim.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    const left = try init(testing.allocator, sim.storage(), specimen);
    defer left.close() catch @panic("close failed");
    const right = try init(testing.allocator, posix.storage(), specimen);
    defer right.close() catch @panic("close failed");
    var model = try Reference.init(testing.allocator, specimen.block_count);
    defer model.deinit();

    _ = try left.checkpoint();
    _ = try model.write(seven.value, &a);
    _ = try model.write(other.value, &b);
    const snapshot = try model.createSnapshot();
    _ = try model.fuaWrite(seven.value, &b);
    for ([_]*Volume{ left, right }) |volume| {
        _ = try volume.write(seven, &a);
        _ = try volume.write(other, &b);
        try testing.expectEqual(snapshot, try volume.createSnapshot());
        _ = try volume.fuaWrite(seven, &b);
    }
    try left.adoptEpoch(.{ .value = 19 });

    try testing.expect(!std.mem.eql(u8, &left.manifest.record.root_digest, &right.manifest.record.root_digest));
    try testing.expect(!std.mem.eql(u8, &left.map.digest(), &right.map.digest()));
    try testing.expect(!std.mem.eql(u8, &model.logicalDigest(), &try model.snapshotLogicalDigest(snapshot)));
    for ([_]*Volume{ left, right }) |volume| {
        try testing.expectEqual(model.logicalDigest(), try volume.logicalDigest());
        try testing.expectEqual(try model.snapshotLogicalDigest(snapshot), try volume.snapshotLogicalDigest(snapshot));
    }
}
