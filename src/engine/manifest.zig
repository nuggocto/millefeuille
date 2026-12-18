const std = @import("std");
const testing = std.testing;
const Storage = @import("storage.zig");
const SimStorage = @import("storage_sim.zig");
const Manifest = @This();
const types = @import("types.zig");

const path = "manifest.mf";
const staging = "restore.tmp";
const magic = "MILLEMF1";
const version = 2;
const restored_version = 3;
const Slot = [4096]u8;
pub const slot_count = 4;
pub const slot_size = @sizeOf(Slot);
const file_size = slot_count * @sizeOf(Slot);
const crc_offset = @sizeOf(Slot) - 4;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

comptime {
    std.debug.assert(slot_count == 4);
    std.debug.assert(slot_size == 4096);
    std.debug.assert(file_size == 16384);
}

pub const InitMode = enum { live, staged };
pub const VolumeId = types.VolumeId;

pub const Record = struct {
    volume_id: VolumeId,
    generation: types.Generation,
    write_epoch: types.WriteEpoch = .{ .value = 0 },
    requires_new_epoch: bool = false,
    durable_seq: types.Sequence,
    checkpoint_id: types.CheckpointId,
    checkpoint_seq: types.Sequence,

    first_segment_id: types.SegmentId,
    last_segment_id: types.SegmentId,
    last_segment_end: u64,
    root_digest: [32]u8,

    fn valid(self: Record) bool {
        return self.checkpoint_seq.value <= self.durable_seq.value and
            self.first_segment_id.value <= self.last_segment_id.value;
    }

    fn follows(self: Record, previous: Record) bool {
        if (!std.mem.eql(u8, &self.volume_id, &previous.volume_id)) return false;
        if (previous.generation.value == std.math.maxInt(u64)) return false;
        if (self.generation.value != previous.generation.value + 1) return false;
        if (self.write_epoch.value < previous.write_epoch.value) return false;
        if (previous.requires_new_epoch and !self.requires_new_epoch and
            self.write_epoch.value == previous.write_epoch.value)
        {
            return false;
        }
        return self.durable_seq.value >= previous.durable_seq.value;
    }

    fn encode(self: Record) Slot {
        std.debug.assert(self.valid());

        var bytes: Slot = @splat(0);
        const format_version: u32 = if (self.requires_new_epoch) restored_version else version;
        @memcpy(bytes[0..8], magic);
        std.mem.writeInt(u32, bytes[8..12], format_version, .little);
        @memcpy(bytes[12..28], &self.volume_id);

        std.mem.writeInt(u64, bytes[28..36], self.generation.value, .little);
        std.mem.writeInt(u64, bytes[36..44], self.durable_seq.value, .little);
        std.mem.writeInt(u64, bytes[44..52], self.checkpoint_id.value, .little);
        std.mem.writeInt(u64, bytes[52..60], self.checkpoint_seq.value, .little);
        std.mem.writeInt(u64, bytes[60..68], self.first_segment_id.value, .little);
        std.mem.writeInt(u64, bytes[68..76], self.last_segment_id.value, .little);
        std.mem.writeInt(u64, bytes[76..84], self.last_segment_end, .little);
        @memcpy(bytes[84..116], &self.root_digest);
        std.mem.writeInt(u64, bytes[116..124], self.write_epoch.value, .little);
        bytes[124] = @intFromBool(self.requires_new_epoch);

        const crc = Crc32c.hash(bytes[0..crc_offset]);
        std.mem.writeInt(u32, bytes[crc_offset..], crc, .little);
        return bytes;
    }

    fn decode(bytes: *const Slot, volume_id: VolumeId) !?Record {
        const checksum = std.mem.readInt(u32, bytes[crc_offset..], .little);
        if (Crc32c.hash(bytes[0..crc_offset]) != checksum) return null;

        const format = std.mem.readInt(u32, bytes[8..12], .little);
        const reserved: usize = switch (format) {
            1 => 116,
            version => 124,
            restored_version => if (bytes[124] == 1) 125 else return error.Corrupt,
            else => return error.Corrupt,
        };
        if (!std.mem.eql(u8, bytes[0..8], magic)) return error.Corrupt;
        if (!std.mem.eql(u8, bytes[12..28], &volume_id)) return error.Corrupt;
        if (!std.mem.allEqual(u8, bytes[reserved..crc_offset], 0)) return error.Corrupt;

        const write_epoch: u64 = if (format == 1)
            0
        else
            std.mem.readInt(u64, bytes[116..124], .little);

        const record: Record = .{
            .volume_id = volume_id,
            .generation = .{ .value = std.mem.readInt(u64, bytes[28..36], .little) },
            .durable_seq = .{ .value = std.mem.readInt(u64, bytes[36..44], .little) },
            .checkpoint_id = .{ .value = std.mem.readInt(u64, bytes[44..52], .little) },
            .checkpoint_seq = .{ .value = std.mem.readInt(u64, bytes[52..60], .little) },
            .first_segment_id = .{ .value = std.mem.readInt(u64, bytes[60..68], .little) },
            .last_segment_id = .{ .value = std.mem.readInt(u64, bytes[68..76], .little) },
            .last_segment_end = std.mem.readInt(u64, bytes[76..84], .little),
            .root_digest = bytes[84..116].*,
            .requires_new_epoch = format == restored_version,
            .write_epoch = .{ .value = write_epoch },
        };

        if (!record.valid()) return error.Corrupt;
        return record;
    }
};

const Copies = [slot_count]?Record;

storage: Storage,
file: Storage.File,
record: Record,
copies: Copies,
staged: bool = false,
state: enum { recovered, ready, recovery_required },

fn select(copies: Copies) !Record {
    var oldest: ?Record = null;
    var newest: ?Record = null;
    var valid: usize = 0;

    for (copies) |copy| {
        const record = copy orelse continue;
        valid += 1;
        if (oldest == null or record.generation.value < oldest.?.generation.value) oldest = record;
        if (newest == null or record.generation.value > newest.?.generation.value) newest = record;
    }

    if (valid < 3) return error.Corrupt;
    const low = oldest.?;
    const high = newest.?;
    if (low.generation.value != high.generation.value and !high.follows(low)) return error.Corrupt;

    var high_count: usize = 0;
    for (copies) |copy| {
        const record = copy orelse continue;
        if (record.generation.value == high.generation.value) {
            if (!std.meta.eql(record, high)) return error.Corrupt;
            high_count += 1;
        } else if (!std.meta.eql(record, low)) return error.Corrupt;
    }

    return if (high_count >= 2) high else low;
}

pub fn create(storage: Storage, initial: Record) !Manifest {
    return createInitial(storage, initial, .live);
}

pub fn createInitial(storage: Storage, initial: Record, mode: InitMode) !Manifest {
    if (!initial.valid()) return error.InvalidRecord;
    if (initial.generation.value != 0 or initial.durable_seq.value != 0) {
        return error.InvalidRecord;
    }

    const staged = mode == .staged;
    const file = try storage.createFile(if (staged) staging else path);
    errdefer storage.closeFile(file) catch {};

    try storage.ftruncate(file, file_size);

    const bytes = initial.encode();
    for (0..slot_count) |index| try writeSlot(storage, file, index, &bytes);

    try Storage.requireSync(storage.fsyncFile(file));
    try Storage.requireSync(storage.fsyncDir());

    return .{
        .storage = storage,
        .file = file,
        .record = initial,
        .copies = @splat(initial),
        .staged = staged,
        .state = .ready,
    };
}

pub fn finishRestore(self: *Manifest) !void {
    if (!self.staged or self.state != .ready) return error.InvalidRestore;
    try self.storage.rename(staging, path);
    try Storage.requireSync(self.storage.fsyncDir());
    self.staged = false;
}

pub fn open(storage: Storage, volume_id: VolumeId) !Manifest {
    const file = storage.openFile(path) catch |err| switch (err) {
        error.FileNotFound => return error.Corrupt,
        else => return err,
    };
    errdefer storage.closeFile(file) catch {};

    if (try storage.fileSize(file) != file_size) return error.Corrupt;

    var copies: Copies = undefined;
    for (&copies, 0..) |*copy, index| {
        var bytes: Slot = undefined;
        storage.readExact(file, &bytes, index * bytes.len) catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
            else => return err,
        };

        copy.* = try Record.decode(&bytes, volume_id);
    }

    return .{
        .storage = storage,
        .file = file,
        .record = try select(copies),
        .copies = copies,
        .state = .recovered,
    };
}

pub fn close(self: *Manifest) !void {
    try self.storage.closeFile(self.file);
}

fn writeSlot(storage: Storage, file: Storage.File, index: usize, bytes: *const Slot) !void {
    std.debug.assert(index < slot_count);
    try storage.writeAll(file, bytes, index * bytes.len);
}

fn replace(self: *Manifest, index: usize, record: Record, bytes: *const Slot) !void {
    std.debug.assert(index < slot_count);
    try writeSlot(self.storage, self.file, index, bytes);
    try Storage.requireSync(self.storage.fsyncFile(self.file));
    self.copies[index] = record;
}

pub fn repair(self: *Manifest) !void {
    switch (self.state) {
        .recovery_required => return error.RecoveryRequired,
        .ready => return,
        .recovered => {},
    }

    self.state = .recovery_required;
    try Storage.requireSync(self.storage.fsyncFile(self.file));
    const bytes = self.record.encode();

    for (self.copies, 0..) |copy, index| {
        if (copy == null) try self.replace(index, self.record, &bytes);
    }

    for (self.copies, 0..) |copy, index| {
        if (copy.?.generation.value != self.record.generation.value) {
            try self.replace(index, self.record, &bytes);
        }
    }

    self.state = .ready;
}

pub fn publish(self: *Manifest, next: Record) !void {
    if (self.state != .ready) return error.RecoveryRequired;
    if (!next.valid() or !next.follows(self.record)) return error.InvalidRecord;

    self.state = .recovery_required;
    const bytes = next.encode();
    for (0..slot_count) |index| try self.replace(index, next, &bytes);

    self.record = next;
    self.state = .ready;
    std.debug.assert(self.record.valid());
}

const initial_record: Record = .{
    .volume_id = @splat(0x71),
    .generation = .{ .value = 0 },
    .durable_seq = .{ .value = 0 },
    .checkpoint_id = .{ .value = 0 },
    .checkpoint_seq = .{ .value = 0 },
    .first_segment_id = .{ .value = 0 },
    .last_segment_id = .{ .value = 0 },
    .last_segment_end = 0,
    .root_digest = @splat(0),
};

const committed: Record = .{
    .volume_id = initial_record.volume_id,
    .generation = .{ .value = 1 },
    .write_epoch = .{ .value = 7 },
    .durable_seq = .{ .value = 19 },
    .checkpoint_id = .{ .value = 7 },
    .checkpoint_seq = .{ .value = 14 },
    .first_segment_id = .{ .value = 6 },
    .last_segment_id = .{ .value = 8 },
    .last_segment_end = 8192,
    .root_digest = @splat(0xaa),
};

const next_record: Record = .{
    .volume_id = initial_record.volume_id,
    .generation = .{ .value = 2 },
    .write_epoch = .{ .value = 11 },
    .durable_seq = .{ .value = 28 },
    .checkpoint_id = .{ .value = 9 },
    .checkpoint_seq = .{ .value = 21 },
    .first_segment_id = .{ .value = 8 },
    .last_segment_id = .{ .value = 11 },
    .last_segment_end = 16384,
    .root_digest = @splat(0xbb),
};

fn baseline(storage: Storage) !Manifest {
    var manifest = try create(storage, initial_record);
    errdefer manifest.close() catch {};

    try manifest.publish(committed);
    return manifest;
}

fn expectRecovery(storage: Storage, expected: Record, all_copies: bool) !void {
    var recovered = try open(storage, expected.volume_id);
    defer recovered.close() catch |err| std.debug.panic("close failed with {t}", .{err});

    try testing.expectEqualDeep(expected, recovered.record);
    if (all_copies) {
        for (recovered.copies) |copy| {
            try testing.expectEqualDeep(@as(?Record, expected), copy);
        }
    }
}

test "Linux manifest survives close and reopen and rejects another volume" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var posix: @import("storage_posix.zig") = .{ .dir = tmp.dir };
    const storage = posix.storage();

    var manifest = try baseline(storage);
    try manifest.close();

    try testing.expectError(error.Corrupt, open(storage, @splat(1)));
    try expectRecovery(storage, committed, true);
}

test "a crash at every publish boundary preserves the committed prefix, including a lost reply" {
    for (0..9) |completed| {
        var sim = SimStorage.init(testing.allocator, 17);
        defer sim.deinit();
        const storage = sim.storage();
        var manifest = try baseline(storage);

        if (completed == 8) {
            try manifest.publish(next_record);
            sim.crash();
        } else {
            sim.crash_at = sim.step + completed + 1;
            try testing.expectError(error.PowerLoss, manifest.publish(next_record));
        }

        const expected = if (completed < 4) committed else next_record;
        try expectRecovery(storage, expected, false);

        var recovered = try open(storage, expected.volume_id);
        try recovered.repair();
        sim.crash();
        try expectRecovery(storage, expected, true);
    }
}

test "every possible torn prefix of every slot preserves the last acknowledged generation" {
    var memory: [128 * 1024]u8 = undefined;
    for (0..slot_count) |index| {
        for (0..@sizeOf(Slot)) |cut| {
            var buffer = std.heap.FixedBufferAllocator.init(&memory);
            var sim = SimStorage.init(buffer.allocator(), 22);
            defer sim.deinit();
            const storage = sim.storage();
            var manifest = try baseline(storage);

            sim.tear_at = sim.step + 2 * index + 1;
            sim.tear_after_bytes = cut;
            try testing.expectError(error.PowerLoss, manifest.publish(next_record));

            var recovered = try open(storage, committed.volume_id);
            defer recovered.close() catch |err| std.debug.panic("close failed with {t}", .{err});
            const record = recovered.record;
            try testing.expect(std.meta.eql(record, committed) or std.meta.eql(record, next_record));
            if (index == 0) try testing.expectEqualDeep(committed, record);
            if (index >= 2) try testing.expectEqualDeep(next_record, record);
        }
    }
}

test "each subset of corrupt acknowledged slots either repairs to four copies or fails closed" {
    for (1..16) |mask| {
        var sim = SimStorage.init(testing.allocator, 31);
        defer sim.deinit();
        const storage = sim.storage();
        var manifest = try baseline(storage);
        try manifest.publish(next_record);

        for (0..slot_count) |index| {
            if (mask & (@as(usize, 1) << @intCast(index)) == 0) continue;
            try sim.corrupt(path, index * @sizeOf(Slot) + 35 + index, 0x80);
        }
        sim.crash();

        if (@popCount(mask) > 1) {
            try testing.expectError(error.Corrupt, open(storage, committed.volume_id));
        } else {
            var recovered = try open(storage, committed.volume_id);
            try testing.expectEqualDeep(next_record, recovered.record);
            try recovered.repair();
            sim.crash();
            try expectRecovery(storage, next_record, true);
        }
    }
}

fn overwriteCopy(manifest: *Manifest, index: usize, record: Record) !void {
    const bytes = record.encode();
    try writeSlot(manifest.storage, manifest.file, index, &bytes);
    try manifest.storage.fsyncFile(manifest.file);
}

test "a checksummed conflict or skipped generation overrides a three-copy majority" {
    var conflict = committed;
    conflict.root_digest[3] ^= 1;
    var skipped = next_record;
    skipped.generation.value += 1;
    var regressed = next_record;
    regressed.durable_seq.value = 18;
    regressed.checkpoint_seq.value = 17;

    for ([_]Record{ conflict, skipped, regressed }) |bad| {
        var sim = SimStorage.init(testing.allocator, 51);
        defer sim.deinit();
        const storage = sim.storage();
        var manifest = try baseline(storage);
        try overwriteCopy(&manifest, 3, bad);
        sim.crash();

        try testing.expectError(error.Corrupt, open(storage, committed.volume_id));
    }
}

test "a crash or tear during repair leaves the same record recoverable" {
    for (1..3) |published| {
        for (1..6) |step| {
            for ([_]bool{ false, true }) |tear| {
                if (tear and step != 2 and step != 4) continue;

                var sim = SimStorage.init(testing.allocator, 24);
                defer sim.deinit();
                const storage = sim.storage();
                var manifest = try baseline(storage);
                sim.tear_at = sim.step + 2 * published + 1;
                sim.tear_after_bytes = 112;
                try testing.expectError(error.PowerLoss, manifest.publish(next_record));

                var recovered = try open(storage, committed.volume_id);
                const expected = if (published == 1) committed else next_record;
                try testing.expectEqualDeep(expected, recovered.record);
                try testing.expectError(error.RecoveryRequired, recovered.publish(next_record));

                if (tear) {
                    sim.tear_at = sim.step + step;
                    sim.tear_after_bytes = 50;
                } else {
                    sim.crash_at = sim.step + step;
                }

                try testing.expectError(error.PowerLoss, recovered.repair());
                try expectRecovery(storage, expected, false);
            }
        }
    }
}

test "each failed publication sync stops admission and a retry cannot advance the frontier" {
    for (0..slot_count) |index| {
        var sim = SimStorage.init(testing.allocator, 66);
        defer sim.deinit();
        const storage = sim.storage();
        var manifest = try baseline(storage);

        sim.fail_sync_at = sim.step + 2 * index + 2;
        try testing.expectError(error.RecoveryRequired, manifest.publish(next_record));
        try testing.expectError(error.RecoveryRequired, manifest.publish(next_record));
        try testing.expectError(error.RecoveryRequired, manifest.repair());

        sim.crash();
        try expectRecovery(storage, if (index < 2) committed else next_record, false);
    }
}

test "initialization requires both the file and directory sync" {
    var sim = SimStorage.init(testing.allocator, 60);
    defer sim.deinit();
    const storage = sim.storage();

    sim.crash_at = 8;
    try testing.expectError(error.PowerLoss, create(storage, initial_record));
    try testing.expectError(error.FileNotFound, storage.statPath(path));
    try testing.expectError(error.Corrupt, open(storage, initial_record.volume_id));

    sim.fail_sync_at = sim.step + 8;
    try testing.expectError(error.RecoveryRequired, create(storage, initial_record));
    sim.crash();
    try testing.expectError(error.FileNotFound, storage.statPath(path));

    _ = try create(storage, initial_record);
    sim.crash();
    try expectRecovery(storage, initial_record, true);
}

test "reordered writes at each sync boundary preserve a complete generation" {
    for (0..slot_count) |index| {
        for (0..32) |seed| {
            var sim = SimStorage.init(testing.allocator, seed);
            defer sim.deinit();
            const storage = sim.storage();
            var manifest = try baseline(storage);

            sim.reorder_on_crash = true;
            sim.crash_at = sim.step + 2 * index + 2;
            try testing.expectError(error.PowerLoss, manifest.publish(next_record));

            var recovered = try open(storage, committed.volume_id);
            const record = recovered.record;
            try testing.expect(std.meta.eql(record, committed) or std.meta.eql(record, next_record));
            if (index == 0) try testing.expectEqualDeep(committed, record);
            if (index >= 2) try testing.expectEqualDeep(next_record, record);

            try recovered.repair();
            sim.crash();
            try expectRecovery(storage, record, true);
        }
    }
}

test "repair removes an abandoned generation before publishing different data" {
    var sim = SimStorage.init(testing.allocator, 33);
    defer sim.deinit();
    const storage = sim.storage();
    var manifest = try baseline(storage);
    sim.crash_at = sim.step + 3;
    try testing.expectError(error.PowerLoss, manifest.publish(next_record));

    var recovered = try open(storage, committed.volume_id);
    try testing.expectEqualDeep(committed, recovered.record);
    try recovered.repair();

    var replacement = next_record;
    replacement.root_digest[7] ^= 0x40;
    try recovered.publish(replacement);
    sim.crash();
    try expectRecovery(storage, replacement, true);
}

test "invalid publications leave the previous generation ready for a valid commit" {
    var sim = SimStorage.init(testing.allocator, 33);
    defer sim.deinit();
    const storage = sim.storage();
    var manifest = try baseline(storage);

    var invalid = next_record;
    invalid.durable_seq.value = committed.durable_seq.value - 1;
    invalid.checkpoint_seq.value = invalid.durable_seq.value;
    try testing.expectError(error.InvalidRecord, manifest.publish(invalid));
    try testing.expectError(error.InvalidRecord, manifest.publish(committed));

    invalid = next_record;
    invalid.volume_id[5] ^= 1;
    try testing.expectError(error.InvalidRecord, manifest.publish(invalid));
    try manifest.publish(next_record);
    sim.crash();
    try expectRecovery(storage, next_record, true);
}

fn reseal(bytes: *Slot) void {
    std.mem.writeInt(u32, bytes[crc_offset..], Crc32c.hash(bytes[0..crc_offset]), .little);
}

test "legacy manifest opens at epoch zero and upgrades through mixed version slots" {
    var sim = SimStorage.init(testing.allocator, 93);
    defer sim.deinit();
    const storage = sim.storage();
    var manifest = try baseline(storage);
    var legacy = committed;
    legacy.write_epoch.value = 0;
    var bytes = legacy.encode();
    std.mem.writeInt(u32, bytes[8..12], 1, .little);
    reseal(&bytes);
    for (0..slot_count) |index| try writeSlot(storage, manifest.file, index, &bytes);
    try storage.fsyncFile(manifest.file);
    try manifest.close();
    sim.crash();

    var recovered = try open(storage, legacy.volume_id);
    try testing.expectEqualDeep(legacy, recovered.record);
    try recovered.repair();
    var upgraded = next_record;
    upgraded.write_epoch.value = 0x0102030405060708;
    sim.crash_at = sim.step + 5;
    try testing.expectError(error.PowerLoss, recovered.publish(upgraded));

    var mixed = try open(storage, legacy.volume_id);
    try testing.expectEqualDeep(upgraded, mixed.record);
    try mixed.repair();
    try storage.readExact(mixed.file, &bytes, 3 * slot_size);
    try testing.expectEqual(2, std.mem.readInt(u32, bytes[8..12], .little));
    try testing.expectEqualSlices(u8, &.{ 8, 7, 6, 5, 4, 3, 2, 1 }, bytes[116..124]);
    sim.crash();
    try expectRecovery(storage, upgraded, true);
}

test "manifest rejects nonzero reserved bytes with valid checksums in either format" {
    for ([_]u32{ 1, 2, 3 }) |format| {
        var bytes = initial_record.encode();
        std.mem.writeInt(u32, bytes[8..12], format, .little);
        if (format == 1) bytes[116] = 1;
        if (format == 2) bytes[124] = 1;
        reseal(&bytes);
        try testing.expectError(error.Corrupt, Record.decode(&bytes, initial_record.volume_id));
    }
}

test "epoch regression fails before publication and during quorum selection" {
    var sim = SimStorage.init(testing.allocator, 94);
    defer sim.deinit();
    const storage = sim.storage();
    var manifest = try baseline(storage);
    var lower = next_record;
    lower.write_epoch.value = committed.write_epoch.value - 1;
    const before = sim.step;
    try testing.expectError(error.InvalidRecord, manifest.publish(lower));
    try testing.expectEqual(before, sim.step);

    try overwriteCopy(&manifest, 0, lower);
    sim.crash();
    try testing.expectError(error.Corrupt, open(storage, committed.volume_id));
}
