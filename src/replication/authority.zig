const std = @import("std");
const testing = std.testing;
const Storage = @import("../engine/storage.zig");
const types = @import("../engine/types.zig");
const Authority = @This();
const VolumeId = types.VolumeId;
const NodeId = types.NodeId;
const WriteEpoch = types.WriteEpoch;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const path = "authority.mf";
const staging = "authority.tmp";
const lock_path = "authority.lock";
const magic = "MILLEAUT";
const version = 1;
const header_size = 16;
const entry_size = 32;
const checksum_size = 4;

pub const Lease = struct {
    volume_id: VolumeId,
    owner: NodeId,
    epoch: WriteEpoch,
};

const Entry = struct {
    volume_id: VolumeId,
    last_epoch: WriteEpoch,
    owner: ?NodeId,
};

allocator: std.mem.Allocator,
storage: Storage,
lock: Storage.File,
entries: []const Entry = &.{},
failed: bool = false,

fn lockDirectory(storage: Storage, create: bool) !Storage.File {
    const file = if (create) try storage.createFile(lock_path) else try storage.openFile(lock_path);
    errdefer storage.closeFile(file) catch {};
    storage.lockExclusive(file) catch |err| switch (err) {
        error.WouldBlock => return error.AuthorityLocked,
        else => return err,
    };

    return file;
}

pub fn init(allocator: std.mem.Allocator, storage: Storage) !Authority {
    const names = try storage.listDir(allocator);
    defer allocator.free(names);
    if (names.len != 0) return error.DirectoryNotEmpty;

    const lock = try lockDirectory(storage, true);
    errdefer storage.closeFile(lock) catch {};
    try Storage.requireSync(storage.fsyncFile(lock));

    var self: Authority = .{ .allocator = allocator, .storage = storage, .lock = lock };
    try self.publish(&.{});
    return self;
}

pub fn open(allocator: std.mem.Allocator, storage: Storage) !Authority {
    const lock = try lockDirectory(storage, false);
    errdefer storage.closeFile(lock) catch {};

    const entries = readCatalog(allocator, storage) catch |err| switch (err) {
        error.Truncated, error.FileNotFound => return error.Corrupt,
        else => return err,
    };
    errdefer allocator.free(entries);

    if (storage.statPath(staging)) |stat| {
        if (stat.kind != .regular) return error.UnsafePath;
        try storage.unlink(staging);
    } else |err| {
        if (err != error.FileNotFound) return err;
    }
    try Storage.requireSync(storage.fsyncDir());

    return .{ .allocator = allocator, .storage = storage, .lock = lock, .entries = entries };
}

pub fn close(self: *Authority) !void {
    self.allocator.free(self.entries);
    try self.storage.closeFile(self.lock);
}

fn readCatalog(allocator: std.mem.Allocator, storage: Storage) ![]Entry {
    const file = try storage.openFile(path);
    const entries = blk: {
        errdefer storage.closeFile(file) catch {};
        break :blk try decodeCatalog(allocator, storage, file);
    };
    errdefer allocator.free(entries);
    try storage.closeFile(file);
    return entries;
}

fn decodeCatalog(allocator: std.mem.Allocator, storage: Storage, file: Storage.File) ![]Entry {
    var header: [header_size]u8 = undefined;
    try storage.readExact(file, &header, 0);
    if (!std.mem.eql(u8, header[0..8], magic) or std.mem.readInt(u32, header[8..12], .little) != version)
        return error.Corrupt;

    const count: usize = std.mem.readInt(u32, header[12..16], .little);
    const size = header_size + count * entry_size + checksum_size;
    if (try storage.fileSize(file) != size) return error.Corrupt;

    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    @memcpy(bytes[0..header_size], &header);
    try storage.readExact(file, bytes[header_size..], header_size);
    const end = size - checksum_size;
    if (Crc32c.hash(bytes[0..end]) != std.mem.readInt(u32, bytes[end..][0..4], .little)) return error.Corrupt;

    const entries = try allocator.alloc(Entry, count);
    errdefer allocator.free(entries);
    for (entries, 0..) |*entry, index| {
        const data = bytes[header_size + index * entry_size ..][0..entry_size];
        const epoch = std.mem.readInt(u64, data[16..24], .little);
        const owner = std.mem.readInt(u64, data[24..32], .little);
        if (epoch == 0) return error.Corrupt;
        if (index > 0 and std.mem.order(u8, &entries[index - 1].volume_id, data[0..16]) != .lt)
            return error.Corrupt;

        entry.* = .{
            .volume_id = data[0..16].*,
            .last_epoch = .{ .value = epoch },
            .owner = if (owner == 0) null else .{ .value = owner },
        };
    }

    return entries;
}

fn publish(self: *Authority, entries: []const Entry) !void {
    const end = header_size + entries.len * entry_size;
    const bytes = try self.allocator.alloc(u8, end + checksum_size);
    defer self.allocator.free(bytes);

    @memcpy(bytes[0..8], magic);
    std.mem.writeInt(u32, bytes[8..12], version, .little);
    std.mem.writeInt(u32, bytes[12..16], @intCast(entries.len), .little);
    for (entries, 0..) |entry, index| {
        const data = bytes[header_size + index * entry_size ..][0..entry_size];
        @memcpy(data[0..16], &entry.volume_id);
        std.mem.writeInt(u64, data[16..24], entry.last_epoch.value, .little);
        std.mem.writeInt(u64, data[24..32], if (entry.owner) |id| id.value else 0, .little);
    }
    std.mem.writeInt(u32, bytes[end..][0..4], Crc32c.hash(bytes[0..end]), .little);

    errdefer self.failed = true;
    try self.storage.publishFile(staging, path, bytes, null);
}

fn lowerBound(self: *const Authority, volume_id: VolumeId) usize {
    var lo: usize = 0;
    var hi: usize = self.entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, &self.entries[mid].volume_id, &volume_id) == .lt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

fn find(self: *const Authority, volume_id: VolumeId) ?Entry {
    const index = self.lowerBound(volume_id);
    if (index < self.entries.len and std.mem.eql(u8, &self.entries[index].volume_id, &volume_id))
        return self.entries[index];
    return null;
}

fn replace(self: *Authority, entry: Entry) !void {
    const index = self.lowerBound(entry.volume_id);

    const insert = index == self.entries.len or !std.mem.eql(u8, &self.entries[index].volume_id, &entry.volume_id);
    if (insert and self.entries.len == std.math.maxInt(u32)) return error.TooManyVolumes;
    const next = try self.allocator.alloc(Entry, self.entries.len + @as(usize, @intFromBool(insert)));
    errdefer self.allocator.free(next);
    @memcpy(next[0..index], self.entries[0..index]);
    next[index] = entry;
    const suffix = if (insert) index else index + 1;
    @memcpy(next[index + 1 ..], self.entries[suffix..]);

    try self.publish(next);
    self.allocator.free(self.entries);
    self.entries = next;
}

pub fn current(self: *const Authority, volume_id: VolumeId) ?Lease {
    if (self.failed) return null;
    const entry = self.find(volume_id) orelse return null;
    return .{ .volume_id = volume_id, .owner = entry.owner orelse return null, .epoch = entry.last_epoch };
}

pub fn lastEpoch(self: *const Authority, volume_id: VolumeId) WriteEpoch {
    const entry = self.find(volume_id) orelse return .{ .value = 0 };
    return entry.last_epoch;
}

pub fn verify(self: *const Authority, volume_id: VolumeId, owner: NodeId, epoch: WriteEpoch) bool {
    const lease = self.current(volume_id) orelse return false;
    return lease.owner.value == owner.value and lease.epoch.value == epoch.value;
}

fn grant(self: *Authority, volume_id: VolumeId, owner: NodeId) !Lease {
    const previous = self.lastEpoch(volume_id);
    if (previous.value == std.math.maxInt(u64)) return error.EpochExhausted;

    const epoch: WriteEpoch = .{ .value = previous.value + 1 };
    try self.replace(.{ .volume_id = volume_id, .owner = owner, .last_epoch = epoch });
    return .{ .volume_id = volume_id, .owner = owner, .epoch = epoch };
}

pub fn acquire(self: *Authority, volume_id: VolumeId, owner: NodeId) !Lease {
    if (self.failed) return error.RecoveryRequired;
    if (owner.value == 0) return error.InvalidOwner;
    if (self.current(volume_id) != null) return error.AlreadyOwned;

    return self.grant(volume_id, owner);
}

pub fn takeover(self: *Authority, volume_id: VolumeId, expected_old_owner: ?NodeId, new_owner: NodeId) !Lease {
    if (self.failed) return error.RecoveryRequired;
    if (new_owner.value == 0) return error.InvalidOwner;
    if (expected_old_owner) |expected| {
        const lease = self.current(volume_id) orelse return error.OwnerMismatch;
        if (lease.owner.value != expected.value) return error.OwnerMismatch;
    }

    return self.grant(volume_id, new_owner);
}

pub fn release(self: *Authority, volume_id: VolumeId, owner: NodeId, epoch: WriteEpoch) !void {
    if (self.failed) return error.RecoveryRequired;
    const lease = self.current(volume_id) orelse return error.NotOwner;
    if (lease.epoch.value != epoch.value) return error.StaleEpoch;
    if (lease.owner.value != owner.value) return error.NotOwner;

    try self.replace(.{ .volume_id = volume_id, .last_epoch = epoch, .owner = null });
}

const SimStorage = @import("../engine/storage_sim.zig");
const PosixStorage = @import("../engine/storage_posix.zig");
const Volume = @import("../engine/volume.zig");
const first: VolumeId = @splat(0x71);
const second: VolumeId = @splat(0x29);
const alice: NodeId = .{ .value = 1 };
const bob: NodeId = .{ .value = 2 };

fn restart(self: *Authority) !Authority {
    const storage = self.storage;
    try self.close();
    if (storage.backend == .sim) storage.backend.sim.crash();
    return open(testing.allocator, storage);
}

fn exercise(storage: Storage, data: Storage) !void {
    var authority = try init(testing.allocator, storage);
    try testing.expectError(error.DirectoryNotEmpty, init(testing.allocator, storage));
    try testing.expectError(error.AuthorityLocked, open(testing.allocator, storage));
    try testing.expectEqual(null, authority.current(first));
    try testing.expectEqual(0, authority.lastEpoch(first).value);
    try testing.expectError(error.InvalidOwner, authority.acquire(first, .{ .value = 0 }));
    try testing.expectError(error.InvalidOwner, authority.takeover(first, null, .{ .value = 0 }));
    try testing.expectError(error.OwnerMismatch, authority.takeover(first, alice, bob));

    const original = try authority.acquire(first, alice);
    const independent = try authority.acquire(second, bob);
    try testing.expectEqual(1, original.epoch.value);
    try testing.expectEqual(1, independent.epoch.value);
    try testing.expectError(error.AlreadyOwned, authority.acquire(first, alice));
    try testing.expectError(error.AlreadyOwned, authority.acquire(first, bob));
    try testing.expectError(error.OwnerMismatch, authority.takeover(first, bob, alice));
    try testing.expectError(error.NotOwner, authority.release(first, bob, original.epoch));
    try testing.expectError(error.AuthorityLocked, open(testing.allocator, storage));

    const volume = try Volume.init(testing.allocator, data, .{ .volume_id = first, .block_count = 4 });
    try volume.adoptEpoch(original.epoch);
    const id: types.BlockId = .{ .value = 3 };
    const block: types.Block = @splat(0x51);
    _ = try volume.fuaWriteWithEpoch(original.epoch, id, &block);

    authority = try restart(&authority);
    try testing.expectEqualDeep(original, authority.current(first).?);
    const replacement = try authority.takeover(first, alice, bob);
    try testing.expectEqual(2, replacement.epoch.value);
    try testing.expect(!authority.verify(first, alice, original.epoch));
    try testing.expect(authority.verify(first, bob, replacement.epoch));
    try volume.adoptEpoch(replacement.epoch);
    try volume.close();
    if (data.backend == .sim) data.backend.sim.crash();

    authority = try restart(&authority);
    try testing.expect(!authority.verify(first, alice, original.epoch));
    try testing.expect(authority.verify(first, bob, replacement.epoch));
    try testing.expectError(error.StaleEpoch, authority.release(first, alice, original.epoch));
    const recovered = try Volume.open(testing.allocator, data);
    defer recovered.close() catch @panic("close failed");
    try testing.expectEqual(replacement.epoch, recovered.writeEpoch());
    try testing.expectError(error.StaleEpoch, recovered.discardWithEpoch(original.epoch, id));
    var out: types.Block = undefined;
    try recovered.read(id, &out);
    try testing.expectEqualSlices(u8, &block, &out);

    try authority.release(first, bob, replacement.epoch);
    authority = try restart(&authority);
    defer authority.close() catch @panic("close failed");
    try testing.expectEqual(null, authority.current(first));
    try testing.expectEqual(2, authority.lastEpoch(first).value);
    try testing.expect(!authority.verify(first, bob, replacement.epoch));
    try testing.expectError(error.NotOwner, authority.release(first, bob, replacement.epoch));
    const renewed = try authority.acquire(first, alice);
    try testing.expectEqual(3, renewed.epoch.value);
    try testing.expectError(error.StaleEpoch, authority.release(first, alice, original.epoch));
    const bumped = try authority.takeover(first, alice, alice);
    try testing.expectEqual(4, bumped.epoch.value);
    try testing.expect(!authority.verify(first, alice, renewed.epoch));
    try testing.expectEqual(5, (try authority.takeover(first, null, bob)).epoch.value);
    try testing.expectEqualDeep(independent, authority.current(second).?);
}

test "authority and volume reject old writers after independent restarts on Linux and simulated storage" {
    var sim = SimStorage.init(testing.allocator, 24);
    defer sim.deinit();
    var data = SimStorage.init(testing.allocator, 25);
    defer data.deinit();
    try exercise(sim.storage(), data.storage());

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var other = testing.tmpDir(.{ .iterate = true });
    defer other.cleanup();
    var posix: PosixStorage = .{ .dir = tmp.dir };
    var volume: PosixStorage = .{ .dir = other.dir };
    try exercise(posix.storage(), volume.storage());
}

const Change = enum {
    acquire,
    takeover,
    release,

    fn perform(self: Change, authority: *Authority) !void {
        switch (self) {
            .acquire => _ = try authority.acquire(first, bob),
            .takeover => _ = try authority.takeover(first, alice, bob),
            .release => try authority.release(first, alice, .{ .value = 1 }),
        }
    }
};

const Fault = union(enum) { crash: u64, tear: usize, sync: u64, acknowledged };

fn interrupt(change: Change, fault: Fault) !void {
    var sim = SimStorage.init(testing.allocator, 78);
    defer sim.deinit();
    sim.reorder_on_crash = true;
    const storage = sim.storage();
    var authority = try init(testing.allocator, storage);
    const unrelated = try authority.acquire(second, bob);
    const previous = try authority.acquire(first, alice);
    if (change == .acquire) try authority.release(first, alice, previous.epoch);
    const before = authority.current(first);

    switch (fault) {
        .crash => |step| sim.crash_at = sim.step + step,
        .tear => |cut| {
            sim.tear_at = sim.step + 2;
            sim.tear_after_bytes = cut;
        },
        .sync => |step| sim.fail_sync_at = sim.step + step,
        .acknowledged => {},
    }

    switch (fault) {
        .crash, .tear => {
            try testing.expectError(error.PowerLoss, change.perform(&authority));
            try testing.expectError(error.InvalidHandle, authority.close());
        },

        .sync => {
            try testing.expectError(error.RecoveryRequired, change.perform(&authority));
            try testing.expect(!authority.verify(first, alice, previous.epoch));
            try testing.expectError(error.RecoveryRequired, authority.takeover(first, null, bob));
            try authority.close();
            sim.crash();
        },

        .acknowledged => {
            try change.perform(&authority);
            sim.crash();
            try testing.expectError(error.InvalidHandle, authority.close());
        },
    }

    var recovered = try open(testing.allocator, storage);
    defer recovered.close() catch @panic("authority close failed");
    try testing.expectEqualDeep(unrelated, recovered.current(second).?);
    try testing.expectError(error.FileNotFound, storage.statPath(staging));
    if (fault != .acknowledged) {
        try testing.expectEqualDeep(before, recovered.current(first));
        try testing.expectEqual(previous.epoch, recovered.lastEpoch(first));
        try change.perform(&recovered);
    }
    if (change == .release) {
        try testing.expectEqual(null, recovered.current(first));
        try testing.expectEqual(1, recovered.lastEpoch(first).value);
        try testing.expectEqual(2, (try recovered.acquire(first, bob)).epoch.value);
    }
    try testing.expect(recovered.verify(first, bob, .{ .value = 2 }));
}

test "authority interruptions cover every publication step, torn image prefix and failed sync" {
    for ([_]Change{ .acquire, .takeover, .release }) |change| {
        for (1..7) |step| try interrupt(change, .{ .crash = step });
        for (0..header_size + 2 * entry_size + checksum_size) |cut| try interrupt(change, .{ .tear = cut });
        for ([_]u64{ 3, 6 }) |step| try interrupt(change, .{ .sync = step });
        try interrupt(change, .acknowledged);
    }
}

test "authority rejects damaged catalogs before removing staging files" {
    var sim = SimStorage.init(testing.allocator, 81);
    defer sim.deinit();
    const storage = sim.storage();
    var authority = try init(testing.allocator, storage);
    _ = try authority.acquire(first, alice);
    try authority.close();
    const temp = try storage.createFile(staging);
    try storage.closeFile(temp);
    try storage.fsyncDir();
    try sim.corrupt(path, header_size + 16, 1);
    sim.crash();
    try testing.expectError(error.Corrupt, open(testing.allocator, storage));
    _ = try storage.statPath(staging);

    try sim.corrupt(path, header_size + 16, 1);
    sim.crash();
    var reopened = try open(testing.allocator, storage);
    defer reopened.close() catch @panic("authority close failed");
    try testing.expect(reopened.verify(first, alice, .{ .value = 1 }));
    try testing.expectError(error.FileNotFound, storage.statPath(staging));
}

fn allocationFailures(memory: std.mem.Allocator) !void {
    var sim = SimStorage.init(testing.allocator, 82);
    defer sim.deinit();
    const storage = sim.storage();
    var initial = try init(testing.allocator, storage);
    _ = try initial.acquire(first, alice);
    try initial.close();

    {
        var authority = try open(memory, storage);
        defer authority.close() catch @panic("authority close failed");
        _ = authority.takeover(first, alice, bob) catch |err| {
            try testing.expect(authority.verify(first, alice, .{ .value = 1 }));
            return err;
        };
    }

    var recovered = try open(testing.allocator, storage);
    defer recovered.close() catch @panic("authority close failed");
    try testing.expect(recovered.verify(first, bob, .{ .value = 2 }));
}

test "allocation failures during authority reopen and replacement preserve the lease and release the lock" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationFailures, .{});
}

test "a vacant epoch at the integer limit cannot wrap or be reissued" {
    var sim = SimStorage.init(testing.allocator, 83);
    defer sim.deinit();
    var authority = try init(testing.allocator, sim.storage());
    try authority.replace(.{ .volume_id = first, .owner = alice, .last_epoch = .{ .value = std.math.maxInt(u64) } });
    try testing.expectError(error.EpochExhausted, authority.takeover(first, alice, bob));
    try authority.release(first, alice, .{ .value = std.math.maxInt(u64) });

    authority = try restart(&authority);
    defer authority.close() catch @panic("close failed");
    try testing.expectError(error.EpochExhausted, authority.acquire(first, bob));
    try testing.expectEqual(null, authority.current(first));
    try testing.expectEqual(std.math.maxInt(u64), authority.lastEpoch(first).value);
}
