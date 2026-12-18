const std = @import("std");
const types = @import("../engine/types.zig");
const Volume = @import("../engine/volume.zig");
const CowMap = @import("../engine/cow_map.zig");
const Storage = @import("../engine/storage.zig");
const ObjectStore = @import("object_store.zig");
const Format = @import("backup_format.zig");
const Blake3 = std.crypto.hash.Blake3;
const Allocator = std.mem.Allocator;
const Backup = @This();

pub const BackupId = Format.BackupId;
pub const Manifest = Format.Manifest;
pub const StepResult = enum { copied_block, copied_map, committed };

allocator: Allocator,
volume: *Volume,
store: ObjectStore,
manifest: Manifest,
baseline: types.SnapshotId,
pin: Volume.ReadPin,
maps: [types.max_snapshots]CowMap,
map_bytes: []u8,

image_index: usize = 0,
block_index: u64 = 0,
logical: Blake3 = Blake3.init(.{}),
state: enum { active, committed, aborted } = .active,

pub fn begin(
    allocator: Allocator,
    volume: *Volume,
    store: ObjectStore,
    id: BackupId,
    epoch: ?types.WriteEpoch,
) !Backup {
    if (volume.state != .healthy) return error.RecoveryRequired;
    if (volume.backup_active) return error.BackupInProgress;
    if (id.value == 0) return error.InvalidBackupId;
    const count = volume.snapshotCount();
    if (count == types.max_snapshots) return error.TooManySnapshots;
    const current = volume.writeEpoch();
    if (epoch) |provided| {
        if (provided.value < current.value) return error.StaleEpoch;
        if (provided.value > current.value) return error.EpochNotAdopted;
    } else if (current.value != 0) return error.EpochRequired;
    if (try store.exists(&Format.manifestKey(id))) return error.ObjectAlreadyExists;

    const geometry = volume.lab.geometry;
    const map_bytes = try Format.initMap(allocator, geometry.block_count);
    errdefer allocator.free(map_bytes);
    const pin = try volume.acquireReadPin();
    errdefer volume.releaseReadPin(pin);

    var manifest: Manifest = .{
        .backup_id = id,
        .geometry = geometry,
        .write_epoch = current,
        .durable_seq = undefined,
        .last_snapshot_id = volume.last_snapshot_id,
        .live = undefined,
        .snapshot_count = count,
    };
    var maps: [types.max_snapshots]CowMap = undefined;
    var captured: usize = 0;
    errdefer for (maps[0..captured]) |*map| map.deinit();

    maps[0] = try volume.map.clone(allocator);
    captured += 1;
    for (volume.snapshots[0..count], 0..) |*snapshot, index| {
        manifest.snapshots[index] = .{ .id = snapshot.descriptor.id, .image = undefined };
        maps[captured] = try snapshot.map.clone(allocator);
        captured += 1;
    }

    const baseline = try volume.createSnapshotWithEpoch(current);
    manifest.durable_seq = volume.frontiers().durable;
    volume.backup_active = true;

    return .{
        .allocator = allocator,
        .volume = volume,
        .store = store,
        .manifest = manifest,
        .baseline = baseline,
        .pin = pin,
        .maps = maps,
        .map_bytes = map_bytes,
    };
}

fn release(self: *Backup) !void {
    self.allocator.free(self.map_bytes);
    for (self.maps[0 .. self.manifest.snapshot_count + 1]) |*map| map.deinit();
    self.volume.releaseReadPin(self.pin);

    self.volume.deleteSnapshotWithEpoch(self.manifest.write_epoch, self.baseline) catch |err| switch (err) {
        error.SnapshotNotFound => {},
        else => return err,
    };
    self.volume.backup_active = false;
}

pub fn abort(self: *Backup) !void {
    if (self.state != .active) return;
    self.state = .aborted;
    try self.release();
}

fn upload(self: *Backup, comptime prefix: *const [3]u8, data: []const u8) !Format.Digest {
    const digest = Format.hash(data);
    if (std.mem.eql(u8, &digest, &Format.zero)) return error.InvalidDigest;
    const key = Format.objectKey(prefix, digest);
    if (!try self.store.exists(&key)) try self.store.put(&key, data);
    return digest;
}

pub fn step(self: *Backup) !StepResult {
    if (self.state != .active) return error.BackupFinished;
    if (self.volume.state != .healthy) return error.RecoveryRequired;
    if (self.volume.writeEpoch().value != self.manifest.write_epoch.value) return error.StaleEpoch;

    if (self.image_index > self.manifest.snapshot_count) {
        var buffer: Manifest.Buffer = undefined;
        try self.store.put(&Format.manifestKey(self.manifest.backup_id), self.manifest.encode(&buffer));
        self.state = .committed;
        try self.release();
        return .committed;
    }

    if (self.block_index < self.manifest.geometry.block_count) {
        var block: types.Block = undefined;
        try self.volume.readMap(&self.maps[self.image_index], .{ .value = self.block_index }, &block);
        const digest = if (std.mem.allEqual(u8, &block, 0)) Format.zero else try self.upload("obj", &block);
        const offset = Format.entryOffset(self.block_index);
        @memcpy(self.map_bytes[offset..][0..32], &digest);
        self.logical.update(&block);
        self.block_index += 1;
        return .copied_block;
    }

    Format.checksum(self.map_bytes);
    const digest = try self.upload("map", self.map_bytes);
    const image = if (self.image_index == 0) &self.manifest.live else &self.manifest.snapshots[self.image_index - 1].image;
    image.map_digest = digest;
    self.logical.final(&image.logical_digest);

    self.logical = Blake3.init(.{});
    self.block_index = 0;
    self.image_index += 1;
    return .copied_map;
}

pub fn run(self: *Backup) !void {
    while (try self.step() != .committed) {}
}

fn fetch(allocator: Allocator, store: ObjectStore, key: []const u8) ![]u8 {
    return store.get(allocator, key) catch |err| switch (err) {
        error.ObjectNotFound => error.BackupIncomplete,
        else => err,
    };
}

pub fn readManifest(allocator: Allocator, store: ObjectStore, id: BackupId) !Manifest {
    if (id.value == 0) return error.InvalidBackupId;
    const bytes = try fetch(allocator, store, &Format.manifestKey(id));
    defer allocator.free(bytes);
    return Manifest.decode(bytes, id);
}

fn readImage(allocator: Allocator, store: ObjectStore, count: u64, image: Format.Image, target: ?*Volume) !void {
    const bytes = try fetch(allocator, store, &Format.objectKey("map", image.map_digest));
    defer allocator.free(bytes);
    var logical = Blake3.init(.{});
    try Format.verifyMap(bytes, count, image.map_digest);

    for (0..count) |index| {
        const block: types.BlockId = .{ .value = index };
        const digest = bytes[Format.entryOffset(index)..][0..32].*;
        if (std.mem.eql(u8, &digest, &Format.zero)) {
            if (target) |volume| {
                if (try volume.map.get(block) != null) _ = try volume.discard(block);
            } else {
                logical.update(&@as(types.Block, @splat(0)));
            }
            continue;
        }

        const data = try fetch(allocator, store, &Format.objectKey("obj", digest));
        defer allocator.free(data);
        if (data.len != types.block_size or std.mem.allEqual(u8, data, 0) or
            !std.mem.eql(u8, &Format.hash(data), &digest)) return error.CorruptBackup;

        const volume = target orelse {
            logical.update(data);
            continue;
        };
        var previous: types.Block = undefined;
        try volume.read(block, &previous);
        if (!std.mem.eql(u8, &previous, data)) _ = try volume.write(block, data[0..types.block_size]);
    }

    var digest: Format.Digest = undefined;
    if (target) |volume| {
        digest = try volume.logicalDigest();
    } else {
        logical.final(&digest);
    }
    if (!std.mem.eql(u8, &digest, &image.logical_digest)) return error.CorruptBackup;
}

pub fn verify(allocator: Allocator, store: ObjectStore, id: BackupId) !void {
    const manifest = try readManifest(allocator, store, id);
    for (manifest.snapshots[0..manifest.snapshot_count]) |snapshot| {
        try readImage(allocator, store, manifest.geometry.block_count, snapshot.image, null);
    }
    try readImage(allocator, store, manifest.geometry.block_count, manifest.live, null);
}

pub fn restore(allocator: Allocator, target: Storage, store: ObjectStore, id: BackupId) !*Volume {
    const manifest = try readManifest(allocator, store, id);
    const live_map = try fetch(allocator, store, &Format.objectKey("map", manifest.live.map_digest));
    defer allocator.free(live_map);
    try Format.verifyMap(live_map, manifest.geometry.block_count, manifest.live.map_digest);

    const volume = try Volume.initRestore(allocator, target, manifest.geometry);
    errdefer volume.close() catch {};

    for (manifest.snapshots[0..manifest.snapshot_count]) |snapshot| {
        try readImage(allocator, store, manifest.geometry.block_count, snapshot.image, volume);
        try volume.restoreSnapshot(snapshot.id);
    }

    try readImage(allocator, store, manifest.geometry.block_count, manifest.live, volume);
    try volume.finishRestore(manifest.last_snapshot_id, manifest.write_epoch);
    return volume;
}
