const std = @import("std");
const testing = std.testing;
const Storage = @import("storage.zig");
const Lab = @import("lab.zig");
const Record = @import("record.zig");
const types = @import("types.zig");
const Location = @import("block_map.zig").Location;
const Segment = @This();

const Summary = struct {
    count: u64 = 0,
    first: types.Sequence = .{ .value = 0 },
    last: types.Sequence = .{ .value = 0 },
    hash: std.crypto.hash.Blake3 = .init(.{}),

    fn add(self: *Summary, sequence: types.Sequence, bytes: []const u8) void {
        if (self.count == 0) self.first = sequence;
        self.count += 1;
        self.last = sequence;
        self.hash.update(bytes);
    }

    fn footer(self: *const Summary, id: types.SegmentId, end: u64) Record.Seal {
        var digest: [32]u8 = undefined;
        self.hash.final(&digest);

        return .{
            .segment_id = id,
            .record_count = self.count,
            .first_seq = self.first,
            .last_seq = self.last,
            .data_end_offset = end,
            .digest = digest,
        };
    }
};

lab: *const Lab,
file: Storage.File,
id: types.SegmentId,
offset: u64 = 0,
previous_last: types.Sequence = .{ .value = 0 },
summary: Summary = .{},

directory_synced: bool = false,
state: enum { active, sealed, recovery_required, closed } = .active,

pub fn fileName(id: types.SegmentId) [23:0]u8 {
    return Storage.numberedName("seg", id.value);
}

pub fn create(lab: *const Lab, id: types.SegmentId) !Segment {
    if (id.value == 0) return error.InvalidSegmentId;
    const storage = try lab.lockedStorage();
    const file = try storage.createFile(&fileName(id));

    return .{ .lab = lab, .id = id, .file = file };
}

pub fn close(self: *Segment) !void {
    if (self.state == .closed) return;
    self.state = .closed;
    try self.lab.storage.closeFile(self.file);
}

fn writable(self: *const Segment) !Storage {
    switch (self.state) {
        .closed => return error.InvalidHandle,
        .recovery_required => return error.RecoveryRequired,
        .active, .sealed => return self.lab.lockedStorage(),
    }
}

pub fn sync(self: *Segment) !void {
    const storage = try self.writable();
    if (self.state == .sealed) return;

    errdefer self.state = .recovery_required;
    try Storage.requireSync(storage.fsyncFile(self.file));
    if (!self.directory_synced) {
        try Storage.requireSync(storage.fsyncDir());
        self.directory_synced = true;
    }
}

pub fn seal(self: *Segment) !void {
    const storage = try self.writable();
    if (self.state == .sealed) return;

    const record: Record = .{
        .sequence = self.summary.last,
        .block_id = .{ .value = 0 },
        .payload = .{ .seal = self.summary.footer(self.id, self.offset) },
    };

    var buffer: Record.Buffer = undefined;
    const bytes = record.encode(&buffer);
    errdefer self.state = .recovery_required;
    try storage.writeAll(self.file, bytes, self.offset);
    try self.sync();

    self.offset += bytes.len;
    self.state = .sealed;
}

pub fn rotate(self: *Segment) !void {
    if (self.id.value == std.math.maxInt(u64)) return error.SegmentIdExhausted;
    try self.seal();

    var next = try create(self.lab, .{ .value = self.id.value + 1 });
    errdefer next.close() catch {};
    next.previous_last = if (self.summary.count == 0) self.previous_last else self.summary.last;
    try self.close();
    self.* = next;
}

fn append(self: *Segment, record: Record) !Location {
    const storage = try self.writable();
    if (record.block_id.value >= self.lab.geometry.block_count) return error.OutOfBounds;
    if (record.sequence.value <= @max(self.summary.last.value, self.previous_last.value))
        return error.InvalidSequence;

    var buffer: Record.Buffer = undefined;
    const bytes = record.encode(&buffer);
    const remaining = self.lab.geometry.segment_max_bytes - self.offset;
    if (self.state == .sealed or remaining < bytes.len + Record.seal_size) try self.rotate();

    const location: Location = .{
        .segment_id = self.id,
        .offset = self.offset,
        .sequence = record.sequence,
    };
    errdefer self.state = .recovery_required;
    try storage.writeAll(self.file, bytes, self.offset);

    self.summary.add(record.sequence, bytes);
    self.offset += bytes.len;
    std.debug.assert(self.offset + Record.seal_size <= self.lab.geometry.segment_max_bytes);
    return location;
}

pub fn appendWrite(
    self: *Segment,
    sequence: types.Sequence,
    block_id: types.BlockId,
    data: *const types.Block,
) !Location {
    return self.append(.{
        .sequence = sequence,
        .block_id = block_id,
        .payload = .{ .write = data },
    });
}

pub fn appendDiscard(
    self: *Segment,
    sequence: types.Sequence,
    block_id: types.BlockId,
) !Location {
    return self.append(.{
        .sequence = sequence,
        .block_id = block_id,
        .payload = .discard,
    });
}

fn openExisting(storage: Storage, id: types.SegmentId) !Storage.File {
    if (id.value == 0) return error.Corrupt;
    return storage.openFile(&fileName(id)) catch |err| switch (err) {
        error.FileNotFound, error.InvalidPath => error.Corrupt,
        else => err,
    };
}

pub const BlockReader = struct {
    lab: *const Lab,
    file: ?Storage.File = null,
    id: types.SegmentId = .{ .value = 0 },
    buffer: Record.Buffer = undefined,

    pub fn close(self: *BlockReader) !void {
        const file = self.file orelse return;
        self.file = null;
        try self.lab.storage.closeFile(file);
    }

    pub fn read(
        self: *BlockReader,
        block_id: types.BlockId,
        location: Location,
    ) !*const types.Block {
        const storage = try self.lab.lockedStorage();
        if (block_id.value >= self.lab.geometry.block_count) return error.Corrupt;
        if (!location.valid(self.lab.geometry.segment_max_bytes)) return error.Corrupt;

        if (self.file == null or self.id.value != location.segment_id.value) {
            try self.close();
            self.file = try openExisting(storage, location.segment_id);
            self.id = location.segment_id;
        }

        return self.readFromOpen(self.file.?, block_id, location);
    }

    pub fn readFromOpen(
        self: *BlockReader,
        file: Storage.File,
        block_id: types.BlockId,
        location: Location,
    ) !*const types.Block {
        const storage = try self.lab.lockedStorage();
        if (block_id.value >= self.lab.geometry.block_count) return error.Corrupt;
        if (!location.valid(self.lab.geometry.segment_max_bytes)) return error.Corrupt;

        storage.readExact(file, &self.buffer, location.offset) catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
            else => return err,
        };

        const record = try Record.decode(&self.buffer);
        if (record.payload != .write) return error.Corrupt;
        if (record.sequence.value != location.sequence.value) return error.Corrupt;
        if (record.block_id.value != block_id.value) return error.Corrupt;

        return record.payload.write;
    }
};

pub fn readOpenBlock(
    lab: *const Lab,
    file: Storage.File,
    location: Location,
    expected_block_id: types.BlockId,
    out: *types.Block,
) !void {
    var reader: BlockReader = .{ .lab = lab };
    const data = try reader.readFromOpen(file, expected_block_id, location);
    out.* = data.*;
}

pub fn readBlock(
    lab: *const Lab,
    id: types.SegmentId,
    offset: u64,
    expected_seq: types.Sequence,
    expected_block_id: types.BlockId,
    out: *types.Block,
) !void {
    var reader: BlockReader = .{ .lab = lab };
    errdefer reader.close() catch {};

    const location: Location = .{
        .segment_id = id,
        .offset = offset,
        .sequence = expected_seq,
    };
    const data = try reader.read(expected_block_id, location);
    try reader.close();
    out.* = data.*;
}

pub const Entry = struct {
    kind: Record.Kind,
    sequence: types.Sequence,
    block_id: types.BlockId,
    offset: u64,
    end_offset: u64,
};

pub const Scanner = struct {
    lab: *const Lab,
    file: ?Storage.File,
    id: types.SegmentId,
    limit: u64,

    offset: u64 = 0,
    summary: Summary = .{},
    sealed: bool = false,
    buf: [32 * 1024]u8 = undefined,
    buf_start: u64 = 0,
    buf_len: usize = 0,

    pub fn close(self: *Scanner) !void {
        const file = self.file orelse return;
        self.file = null;
        try self.lab.storage.closeFile(file);
    }

    pub fn takeSegment(self: *Scanner, previous_last: types.Sequence) !Segment {
        const file = self.file orelse return error.InvalidHandle;
        if (self.offset != self.limit) return error.IncompleteScan;

        self.file = null;
        return .{
            .lab = self.lab,
            .file = file,
            .id = self.id,
            .offset = self.offset,
            .previous_last = previous_last,
            .summary = self.summary,
            .directory_synced = true,
            .state = if (self.sealed) .sealed else .active,
        };
    }

    fn slice(self: *Scanner, file: Storage.File, storage: Storage, needed: usize) ![]const u8 {
        if (self.offset < self.buf_start or self.offset - self.buf_start + needed > self.buf_len) {
            const chunk: usize = @intCast(@min(@as(u64, self.buf.len), self.limit - self.offset));
            try storage.readExact(file, self.buf[0..chunk], self.offset);
            self.buf_start = self.offset;
            self.buf_len = chunk;
        }
        const rel: usize = @intCast(self.offset - self.buf_start);
        return self.buf[rel..][0..needed];
    }

    pub fn next(self: *Scanner) !?Entry {
        const file = self.file orelse return error.InvalidHandle;
        const storage = try self.lab.lockedStorage();
        if (self.offset == self.limit) return null;

        const remaining = self.limit - self.offset;
        if (remaining < Record.header_size) return error.Truncated;
        const header = try self.slice(file, storage, Record.header_size);
        const kind = try Record.parseHeader(header);
        if (kind.size() > remaining) return error.Truncated;

        const bytes = try self.slice(file, storage, kind.size());
        const record = try Record.decodeWithKind(bytes, kind);
        const end = self.offset + bytes.len;

        switch (record.payload) {
            .seal => |footer| {
                const expected = self.summary.footer(self.id, self.offset);
                if (end != self.limit or !std.meta.eql(footer, expected)) return error.Corrupt;
                self.sealed = true;
            },
            .write, .discard => {
                if (record.block_id.value >= self.lab.geometry.block_count) return error.Corrupt;
                if (record.sequence.value <= self.summary.last.value) return error.Corrupt;
                if (end > self.lab.geometry.segment_max_bytes - Record.seal_size) {
                    return error.Corrupt;
                }

                self.summary.add(record.sequence, bytes);
            },
        }

        const entry: Entry = .{
            .kind = kind,
            .sequence = record.sequence,
            .block_id = record.block_id,
            .offset = self.offset,
            .end_offset = end,
        };
        self.offset = end;
        return entry;
    }
};

pub fn scan(lab: *const Lab, id: types.SegmentId, limit_offset: ?u64) !Scanner {
    const storage = try lab.lockedStorage();
    const file = try openExisting(storage, id);
    errdefer storage.closeFile(file) catch {};

    const size = try storage.fileSize(file);
    const limit = limit_offset orelse size;
    if (limit > size) return error.Truncated;
    if (limit > lab.geometry.segment_max_bytes) return error.Corrupt;

    return .{ .lab = lab, .file = file, .id = id, .limit = limit };
}

const geometry: Lab.Geometry = .{
    .volume_id = @splat(1),
    .block_count = 8,
    .segment_max_bytes = Record.write_size + Record.discard_size + Record.seal_size,
};
const first_id: types.SegmentId = .{ .value = 1 };
const first_seq: types.Sequence = .{ .value = 1 };
const block: types.BlockId = .{ .value = 7 };
const sample_block: types.Block = @splat(0x71);

test "segment filenames round trip only in canonical form" {
    try testing.expectEqualStrings("seg-0000000000000001.mf", &fileName(first_id));
    const max: types.SegmentId = .{ .value = std.math.maxInt(u64) };
    try testing.expectEqual(max.value, Storage.parseNumberedName("seg", &fileName(max)));

    for ([_][]const u8{
        "seg-0000000000000000.mf",
        "seg-000000000000000A.mf",
        "seg-00000000000000_1.mf",
        "seg-0000000000000001.mf.tmp",
        "seg-1.mf",
        "foo-0000000000000001.mf",
        "seg-0000000000000001.db",
    }) |name| try testing.expectEqual(@as(?u64, null), Storage.parseNumberedName("seg", name));
}

fn exerciseSegments(storage: Storage) !void {
    var lab = try Lab.init(storage, testing.allocator, geometry);
    defer lab.close() catch @panic("lock close failed");
    var active = try create(&lab, first_id);
    defer active.close() catch @panic("segment close failed");

    const first = try active.appendWrite(first_seq, block, &sample_block);
    try testing.expectError(error.InvalidSequence, active.appendDiscard(first_seq, block));
    try testing.expectError(error.OutOfBounds, active.appendDiscard(.{ .value = 2 }, .{ .value = 8 }));
    const discard = try active.appendDiscard(.{ .value = 2 }, block);
    try testing.expectEqual(first_id, discard.segment_id);
    try testing.expectEqual(Record.write_size, discard.offset);

    const other: types.Block = @splat(2);
    const second = try active.appendWrite(.{ .value = 3 }, block, &other);
    try testing.expectEqual(2, second.segment_id.value);
    try testing.expectEqual(0, second.offset);
    try testing.expectEqual(geometry.segment_max_bytes, (try storage.statPath(&fileName(first_id))).size);

    const third = try active.appendWrite(.{ .value = 4 }, block, &sample_block);
    try testing.expectEqual(3, third.segment_id.value);
    try active.seal();
    try active.rotate();
    try testing.expectError(error.InvalidSequence, active.appendDiscard(third.sequence, block));

    var out: types.Block = undefined;
    try readBlock(&lab, first.segment_id, first.offset, first.sequence, block, &out);
    try testing.expectEqual(sample_block, out);
    try readBlock(&lab, second.segment_id, second.offset, second.sequence, block, &out);
    try testing.expectEqual(other, out);

    try testing.expectError(error.Corrupt, readBlock(&lab, first_id, 0, second.sequence, block, &out));
    try testing.expectError(error.Corrupt, readBlock(&lab, first_id, 0, first_seq, .{ .value = 0 }, &out));
    try testing.expectError(error.Corrupt, readBlock(&lab, first_id, discard.offset, discard.sequence, block, &out));
    try testing.expectError(error.Corrupt, readBlock(&lab, .{ .value = 9 }, 0, first_seq, block, &out));
    try testing.expectEqual(other, out);

    var replay = try scan(&lab, first_id, null);
    defer replay.close() catch @panic("scanner close failed");
    const write = (try replay.next()).?;
    try testing.expectEqual(Record.Kind.write, write.kind);
    try testing.expectEqual(block, write.block_id);
    try testing.expectEqual(first_seq, write.sequence);
    try testing.expectEqual(discard.offset, write.end_offset);
    const removed = (try replay.next()).?;
    try testing.expectEqual(Record.Kind.discard, removed.kind);
    try testing.expectEqual(discard.offset, removed.offset);
    try testing.expectEqual(Record.Kind.seal, (try replay.next()).?.kind);
    try testing.expectEqual(null, try replay.next());

    for ([_]Location{ second, third }) |location| {
        var reader = try scan(&lab, location.segment_id, null);
        defer reader.close() catch @panic("scanner close failed");
        try testing.expectEqual(location.sequence, (try reader.next()).?.sequence);
        try testing.expectEqual(Record.Kind.seal, (try reader.next()).?.kind);
        try testing.expectEqual(null, try reader.next());
    }
}

fn exerciseDamage(storage: Storage) !void {
    var lab = try Lab.init(storage, testing.allocator, geometry);
    defer lab.close() catch @panic("lock close failed");
    var active = try create(&lab, first_id);
    defer active.close() catch @panic("segment close failed");

    _ = try active.appendWrite(first_seq, block, &sample_block);
    try active.seal();
    try storage.writeAll(active.file, "x", Record.header_size + 7);
    var out: types.Block = @splat(42);
    try testing.expectError(error.Corrupt, readBlock(&lab, first_id, 0, first_seq, block, &out));
    try testing.expect(std.mem.allEqual(u8, &out, 42));

    var damaged = try scan(&lab, first_id, null);
    defer damaged.close() catch @panic("scanner close failed");
    try testing.expectError(error.Corrupt, damaged.next());

    const replacement: types.Block = @splat(3);
    const record: Record = .{ .sequence = first_seq, .block_id = block, .payload = .{ .write = &replacement } };
    var buffer: Record.Buffer = undefined;
    try storage.writeAll(active.file, record.encode(&buffer), 0);

    var stale_seal = try scan(&lab, first_id, null);
    defer stale_seal.close() catch @panic("scanner close failed");
    try testing.expectEqual(Record.Kind.write, (try stale_seal.next()).?.kind);
    try testing.expectError(error.Corrupt, stale_seal.next());

    try storage.ftruncate(active.file, Record.write_size + 5);
    var torn = try scan(&lab, first_id, null);
    defer torn.close() catch @panic("scanner close failed");
    _ = try torn.next();
    try testing.expectError(error.Truncated, torn.next());

    var prefix = try scan(&lab, first_id, Record.write_size);
    defer prefix.close() catch @panic("scanner close failed");
    _ = try prefix.next();
    try testing.expectEqual(null, try prefix.next());
    try testing.expectError(error.Truncated, scan(&lab, first_id, active.offset));
}

const test_storage = @import("test_storage.zig");

test "Linux appends, verifies reads and rotates at the seal reserve" {
    try test_storage.runPosix(exerciseSegments);
}

test "Linux detects damaged payloads, stale seal digests and truncated tails" {
    try test_storage.runPosix(exerciseDamage);
}

test "simulator appends, verifies reads and rotates at the seal reserve" {
    try test_storage.runSim(17, exerciseSegments);
}

test "simulator detects damaged payloads, stale seal digests and truncated tails" {
    try test_storage.runSim(31, exerciseDamage);
}

test "power loss before the directory sync loses the segment entry" {
    var sim = @import("storage_sim.zig").init(testing.allocator, 22);
    defer sim.deinit();
    const storage = sim.storage();
    var lab = try Lab.init(storage, testing.allocator, geometry);
    var active = try create(&lab, first_id);
    _ = try active.appendWrite(first_seq, block, &sample_block);

    sim.crash_at = sim.step + 3;
    try testing.expectError(error.PowerLoss, active.seal());
    try testing.expectError(error.FileNotFound, storage.statPath(&fileName(first_id)));
}

test "a torn append after a sync preserves the preceding scan limit" {
    var sim = @import("storage_sim.zig").init(testing.allocator, 20);
    defer sim.deinit();
    const storage = sim.storage();
    var lab = try Lab.init(storage, testing.allocator, geometry);
    var active = try create(&lab, first_id);
    _ = try active.appendDiscard(first_seq, block);
    try active.sync();
    const end = active.offset;

    sim.tear_at = sim.step + 1;
    sim.tear_after_bytes = Record.header_size + 100;
    try testing.expectError(error.PowerLoss, active.appendWrite(.{ .value = 2 }, block, &sample_block));

    var reopened = try Lab.open(storage);
    defer reopened.close() catch @panic("lock close failed");
    var full = try scan(&reopened, first_id, null);
    defer full.close() catch @panic("scanner close failed");
    try testing.expectEqual(Record.Kind.discard, (try full.next()).?.kind);
    try testing.expectError(error.Truncated, full.next());

    var prefix = try scan(&reopened, first_id, end);
    defer prefix.close() catch @panic("scanner close failed");
    try testing.expectEqual(Record.Kind.discard, (try prefix.next()).?.kind);
    try testing.expectEqual(null, try prefix.next());
}

test "a failed file or directory sync blocks future appends and rotation" {
    for (1..3) |step| {
        var sim = @import("storage_sim.zig").init(testing.allocator, 23);
        defer sim.deinit();
        const storage = sim.storage();
        var lab = try Lab.init(storage, testing.allocator, geometry);
        defer lab.close() catch @panic("lock close failed");
        var active = try create(&lab, first_id);
        defer active.close() catch @panic("segment close failed");
        _ = try active.appendWrite(first_seq, block, &sample_block);

        sim.fail_sync_at = sim.step + step;
        try testing.expectError(error.RecoveryRequired, active.sync());
        try testing.expectError(error.RecoveryRequired, active.appendDiscard(.{ .value = 2 }, block));
        try testing.expectError(error.RecoveryRequired, active.rotate());
    }
}

test "rotation persists the sealed segment and mapped write before the next directory sync" {
    const BlockMap = @import("block_map.zig");
    var sim = @import("storage_sim.zig").init(testing.allocator, 15);
    defer sim.deinit();
    const storage = sim.storage();
    var lab = try Lab.init(storage, testing.allocator, geometry);
    var active = try create(&lab, first_id);
    var map = try BlockMap.init(testing.allocator, geometry.block_count);
    defer map.deinit();

    _ = try active.appendDiscard(first_seq, block);
    try map.put(block, try active.appendWrite(.{ .value = 2 }, block, &sample_block));
    const encoded = try map.encode(testing.allocator);
    defer testing.allocator.free(encoded);
    const tail = try active.appendDiscard(.{ .value = 3 }, block);
    sim.crash();

    var reopened = try Lab.open(storage);
    defer reopened.close() catch @panic("lock close failed");
    try testing.expectError(error.FileNotFound, storage.statPath(&fileName(tail.segment_id)));

    var scanner = try scan(&reopened, first_id, null);
    defer scanner.close() catch @panic("scanner close failed");
    while (try scanner.next() != null) {}
    try testing.expect(scanner.sealed);

    var restored = try BlockMap.decode(testing.allocator, encoded, geometry.block_count, geometry.segment_max_bytes);
    defer restored.deinit();
    const location = (try restored.get(block)).?;
    var out: types.Block = undefined;
    try readBlock(&reopened, location.segment_id, location.offset, location.sequence, block, &out);
    try testing.expectEqual(sample_block, out);
}
