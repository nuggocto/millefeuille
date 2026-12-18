const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Record = @import("record.zig");
const BlockMap = @import("block_map.zig");
const Location = BlockMap.Location;
const CowMap = @This();

pub const page_blocks = 1024;

const Page = struct {
    owner: std.mem.Allocator,
    ref_count: usize = 1,
    live_count: u16 = 0,
    entries: [page_blocks]Location = @splat(.empty),

    fn release(self: *Page) void {
        std.debug.assert(self.ref_count > 0);
        self.ref_count -= 1;
        if (self.ref_count == 0) self.owner.destroy(self);
    }
};

pub const Entry = struct {
    block_id: types.BlockId,
    location: Location,
};

pub const Iterator = struct {
    pages: []const ?*Page,
    page_index: usize = 0,
    slot_index: usize = 0,

    pub fn next(self: *Iterator) ?Entry {
        while (self.page_index < self.pages.len) {
            const page = self.pages[self.page_index] orelse {
                self.page_index += 1;
                self.slot_index = 0;
                continue;
            };

            while (self.slot_index < page_blocks) {
                const idx = self.slot_index;
                self.slot_index += 1;

                const location = page.entries[idx];
                if (!location.isEmpty()) {
                    return .{
                        .block_id = .{ .value = self.page_index * page_blocks + idx },
                        .location = location,
                    };
                }
            }

            self.page_index += 1;
            self.slot_index = 0;
        }

        return null;
    }
};

pub const Stats = struct {
    table_bytes: usize,
    allocated_pages: usize = 0,
    shared_pages: usize = 0,
    unique_pages: usize = 0,
    exclusive_bytes: usize,
    total_referenced_bytes: usize,
    live_blocks: usize = 0,
};

allocator: std.mem.Allocator,
block_count: u64,
pages: []?*Page,

pub fn init(allocator: std.mem.Allocator, block_count: u64) !CowMap {
    const count = block_count / page_blocks + @as(usize, @intFromBool(block_count % page_blocks != 0));
    const pages = try allocator.alloc(?*Page, count);
    @memset(pages, null);

    return .{ .allocator = allocator, .block_count = block_count, .pages = pages };
}

pub fn deinit(self: *CowMap) void {
    self.clear();
    self.allocator.free(self.pages);
}

pub fn clear(self: *CowMap) void {
    for (self.pages) |*slot| {
        const page = slot.* orelse continue;
        page.release();
        slot.* = null;
    }
}

pub fn clone(self: *const CowMap, allocator: std.mem.Allocator) !CowMap {
    const pages = try allocator.dupe(?*Page, self.pages);
    for (pages) |slot| {
        if (slot) |page| page.ref_count += 1;
    }

    return .{ .allocator = allocator, .block_count = self.block_count, .pages = pages };
}

pub fn shareMatchingPages(self: *CowMap, previous: *const CowMap) void {
    std.debug.assert(self.block_count == previous.block_count);

    for (self.pages, previous.pages) |*slot, prior| {
        const page = slot.* orelse continue;
        const candidate = prior orelse continue;
        if (page == candidate or page.live_count != candidate.live_count) continue;

        for (&page.entries, &candidate.entries) |entry, other| {
            if (!std.meta.eql(entry, other)) break;
        } else {
            candidate.ref_count += 1;
            page.release();
            slot.* = candidate;
        }
    }
}

pub fn iterator(self: *const CowMap) Iterator {
    return .{ .pages = self.pages };
}

pub fn get(self: *const CowMap, block: types.BlockId) !?Location {
    if (block.value >= self.block_count) return error.OutOfBounds;
    const page = self.pages[block.value / page_blocks] orelse return null;
    const location = page.entries[block.value % page_blocks];
    return if (location.isEmpty()) null else location;
}

fn writablePage(self: *CowMap, slot: *?*Page) !*Page {
    if (slot.*) |page| {
        if (page.ref_count == 1) return page;
    }

    const fresh = try self.allocator.create(Page);
    fresh.owner = self.allocator;
    fresh.ref_count = 1;
    if (slot.*) |shared| {
        fresh.live_count = shared.live_count;
        @memcpy(&fresh.entries, &shared.entries);
        shared.release();
    } else {
        fresh.live_count = 0;
        @memset(&fresh.entries, .empty);
    }

    slot.* = fresh;
    return fresh;
}

pub fn put(self: *CowMap, block: types.BlockId, location: Location) !void {
    if (block.value >= self.block_count) return error.OutOfBounds;
    if (!location.valid(std.math.maxInt(i64))) return error.InvalidLocation;

    const page = try self.writablePage(&self.pages[block.value / page_blocks]);
    const entry = &page.entries[block.value % page_blocks];
    if (entry.isEmpty()) page.live_count += 1;
    entry.* = location;
}

pub fn discard(self: *CowMap, block: types.BlockId) !void {
    if (block.value >= self.block_count) return error.OutOfBounds;
    const slot = &self.pages[block.value / page_blocks];
    const page = slot.* orelse return;
    const index = block.value % page_blocks;
    if (page.entries[index].isEmpty()) return;

    if (page.live_count == 1) {
        page.release();
        slot.* = null;
        return;
    }

    const writable = try self.writablePage(slot);
    writable.entries[index] = .empty;
    writable.live_count -= 1;
}

pub fn compareAndRelocate(
    self: *CowMap,
    block: types.BlockId,
    expected: Location,
    replacement: Location,
) !bool {
    if (block.value >= self.block_count) return error.OutOfBounds;
    if (!replacement.valid(std.math.maxInt(i64))) return error.InvalidLocation;

    const current = try self.get(block) orelse return false;
    if (!std.meta.eql(current, expected)) return false;

    try self.put(block, replacement);
    return true;
}

pub fn memoryStats(self: *const CowMap) Stats {
    const table_bytes = self.pages.len * @sizeOf(?*Page);
    var stats: Stats = .{
        .table_bytes = table_bytes,
        .exclusive_bytes = table_bytes,
        .total_referenced_bytes = table_bytes,
    };
    for (self.pages) |slot| {
        const page = slot orelse continue;
        stats.live_blocks += page.live_count;
        stats.allocated_pages += 1;
        stats.total_referenced_bytes += @sizeOf(Page);
        if (page.ref_count == 1) {
            stats.unique_pages += 1;
            stats.exclusive_bytes += @sizeOf(Page);
        } else {
            stats.shared_pages += 1;
        }
    }
    return stats;
}

fn serialize(self: *const CowMap, output: ?[]u8) [32]u8 {
    var encoder = BlockMap.Encoder.start(self.block_count, output);
    for (self.pages, 0..) |slot, index| {
        const page = slot orelse continue;
        encoder.addLocations(index * page_blocks, &page.entries);
    }

    return encoder.finish();
}

pub fn digest(self: *const CowMap) [32]u8 {
    return self.serialize(null);
}

pub const Encoded = struct {
    bytes: []u8,
    digest: [32]u8,
};

pub fn encodeWithDigest(self: *const CowMap, allocator: std.mem.Allocator) !Encoded {
    const size = BlockMap.Encoder.encodedSize(self.memoryStats().live_blocks);
    const bytes = try allocator.alloc(u8, size);
    const root = self.serialize(bytes);
    return .{ .bytes = bytes, .digest = root };
}

pub fn encode(self: *const CowMap, allocator: std.mem.Allocator) ![]u8 {
    return (try self.encodeWithDigest(allocator)).bytes;
}

pub fn decode(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    block_count: u64,
    segment_max_bytes: u64,
) !CowMap {
    return BlockMap.decodeAs(CowMap, allocator, bytes, block_count, segment_max_bytes);
}

fn locationFor(index: u64) Location {
    return .{
        .segment_id = .{ .value = index / 200 + 1 },
        .offset = index % 200 * Record.write_size,
        .sequence = .{ .value = index + 1 },
    };
}

test "a flat checkpoint with a missing middle page round trips byte for byte" {
    const hex = "4d464d41503030310708000000000000" ++
        "0300000000000000010000000000000000000000000000000100000000000000" ++
        "060800000000000041010000000000002410000000000000e903000000000000" ++
        "ce480e3f3cdb1fa3a4b82c868483643e36c715f5e3732b9e1331df0b38a6d2e6";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);

    const limit = types.default_specimen_segment_bytes;
    var map = try decode(testing.allocator, &bytes, 2055, limit);
    defer map.deinit();
    try testing.expectEqual(2, map.memoryStats().allocated_pages);
    try testing.expectEqual(locationFor(0), (try map.get(.{ .value = 3 })).?);
    const last: Location = .{ .segment_id = .{ .value = 321 }, .offset = 4132, .sequence = .{ .value = 1001 } };
    try testing.expectEqual(last, (try map.get(.{ .value = 2054 })).?);
    try testing.expectEqualSlices(u8, bytes[bytes.len - 32 ..], &map.digest());

    const encoded = try map.encode(testing.allocator);
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, &bytes, encoded);
    try testing.expectError(error.Corrupt, decode(testing.allocator, &bytes, 2055, Record.write_size + Record.seal_size));
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes[0 .. bytes.len - 1], 2055, limit));
    bytes[16] ^= 1;
    try testing.expectError(error.Corrupt, decode(testing.allocator, &bytes, 2055, limit));
}

test "dense specimen shares every page, splits one and frees it on last discard" {
    const blocks = types.default_specimen_blocks;
    var meter = testing.FailingAllocator.init(testing.allocator, .{});
    var map = try init(meter.allocator(), blocks);
    defer map.deinit();

    const empty = map.memoryStats();
    try testing.expectEqual(0, empty.allocated_pages);
    try testing.expectEqual(16 * @sizeOf(?*Page), empty.table_bytes);
    try testing.expectEqual(empty.table_bytes, meter.allocated_bytes);

    for (0..blocks) |i| try map.put(.{ .value = i }, locationFor(i));
    const dense = map.memoryStats();
    try testing.expectEqual(blocks, dense.live_blocks);
    try testing.expectEqual(16, dense.allocated_pages);
    try testing.expectEqual(dense.total_referenced_bytes, meter.allocated_bytes);

    var copy = try map.clone(meter.allocator());
    defer copy.deinit();

    const shared = copy.memoryStats();
    try testing.expectEqual(16, shared.shared_pages);
    try testing.expectEqual(0, shared.unique_pages);
    try testing.expectEqual(shared.table_bytes, shared.exclusive_bytes);
    try testing.expectEqual(dense.total_referenced_bytes + shared.table_bytes, meter.allocated_bytes);

    const block: types.BlockId = .{ .value = page_blocks + 7 };
    try copy.put(block, locationFor(blocks));
    const split = copy.memoryStats();
    try testing.expectEqual(1, split.unique_pages);
    try testing.expectEqual(15, split.shared_pages);
    try testing.expectEqual(blocks, split.live_blocks);
    try testing.expectEqual(dense.total_referenced_bytes + split.exclusive_bytes, meter.allocated_bytes);
    try testing.expectEqual(locationFor(block.value), (try map.get(block)).?);

    for (page_blocks..2 * page_blocks) |i| try copy.discard(.{ .value = i });
    try testing.expectEqual(15, copy.memoryStats().allocated_pages);
    try testing.expectEqual(blocks - page_blocks, copy.memoryStats().live_blocks);
    try testing.expectEqual(@sizeOf(Page), meter.freed_bytes);
    try testing.expectEqual(null, try copy.get(block));

    copy.clear();
    try testing.expectEqual(empty, copy.memoryStats());
    try testing.expectEqual(dense, map.memoryStats());
}

test "stale relocations and empty or last-entry discards need no allocation" {
    var map = try init(testing.allocator, page_blocks + 1);
    defer map.deinit();

    const block: types.BlockId = .{ .value = 7 };
    const original = locationFor(7);
    const replacement = locationFor(500);
    try map.put(block, original);

    var meter = testing.FailingAllocator.init(testing.allocator, .{});
    var copy = try map.clone(meter.allocator());
    defer copy.deinit();
    meter.fail_index = meter.alloc_index;

    var stale: [3]Location = @splat(original);
    stale[0].segment_id.value += 1;
    stale[1].offset += 1;
    stale[2].sequence.value += 1;
    for (stale) |expected| {
        try testing.expect(!try copy.compareAndRelocate(block, expected, replacement));
    }

    try copy.discard(.{ .value = page_blocks });
    try copy.discard(.{ .value = 0 });
    try testing.expect(!try copy.compareAndRelocate(.{ .value = 0 }, original, replacement));
    try testing.expectEqual(1, copy.memoryStats().shared_pages);

    try copy.discard(block);
    try testing.expectEqual(0, copy.memoryStats().allocated_pages);
    try testing.expectEqual(original, (try map.get(block)).?);
    try testing.expect(!meter.has_induced_failure);

    var other = try map.clone(testing.allocator);
    defer other.deinit();
    try testing.expect(try other.compareAndRelocate(block, original, replacement));
    try testing.expectEqual(1, other.memoryStats().unique_pages);
    try testing.expectEqual(replacement, (try other.get(block)).?);
    try testing.expectEqual(original, (try map.get(block)).?);
}

test "invalid locations and blocks beyond a partial page leave the map empty" {
    var map = try init(testing.allocator, page_blocks + 1);
    defer map.deinit();

    const outside: types.BlockId = .{ .value = page_blocks + 1 };
    const valid = locationFor(0);
    try testing.expectError(error.OutOfBounds, map.get(outside));
    try testing.expectError(error.OutOfBounds, map.put(outside, valid));
    try testing.expectError(error.OutOfBounds, map.discard(outside));
    try testing.expectError(error.OutOfBounds, map.compareAndRelocate(outside, valid, valid));

    const block: types.BlockId = .{ .value = page_blocks };
    var invalid: [3]Location = @splat(valid);
    invalid[0].sequence.value = 0;
    invalid[1].segment_id.value = 0;
    invalid[2].offset = std.math.maxInt(u64);
    for (invalid) |replacement| {
        try testing.expectError(error.InvalidLocation, map.put(block, replacement));
        try testing.expectError(error.InvalidLocation, map.compareAndRelocate(block, valid, replacement));
    }
    try testing.expectEqual(0, map.memoryStats().allocated_pages);
}

test "a clone can outlive its source and releases pages through their original allocator" {
    var owner = testing.FailingAllocator.init(testing.allocator, .{});
    var copy = blk: {
        var map = try init(owner.allocator(), 1);
        defer map.deinit();
        try map.put(.{ .value = 0 }, locationFor(0));
        break :blk try map.clone(testing.allocator);
    };
    defer copy.deinit();

    try testing.expectEqual(locationFor(0), (try copy.get(.{ .value = 0 })).?);
    try testing.expectEqual(@sizeOf(Page), owner.allocated_bytes - owner.freed_bytes);
    copy.clear();
    try testing.expectEqual(owner.allocated_bytes, owner.freed_bytes);
}

test "failed clones and page splits preserve both maps and their reference counts" {
    var map = try init(testing.allocator, page_blocks + 1);
    defer map.deinit();

    const block: types.BlockId = .{ .value = 0 };
    try map.put(block, locationFor(0));
    try map.put(.{ .value = 1 }, locationFor(1));
    const before = map.digest();

    var meter = testing.FailingAllocator.init(testing.allocator, .{});
    var copy = try map.clone(meter.allocator());
    defer copy.deinit();
    meter.fail_index = meter.alloc_index;

    try testing.expectError(error.OutOfMemory, copy.clone(meter.allocator()));
    try testing.expectError(error.OutOfMemory, copy.put(.{ .value = page_blocks }, locationFor(2)));
    try testing.expectError(error.OutOfMemory, copy.put(block, locationFor(2)));
    try testing.expectError(error.OutOfMemory, copy.discard(block));
    try testing.expectError(error.OutOfMemory, copy.compareAndRelocate(block, locationFor(0), locationFor(2)));
    try testing.expectEqual(before, map.digest());
    try testing.expectEqual(before, copy.digest());
    try testing.expectEqual(1, copy.memoryStats().shared_pages);

    copy.clear();
    try testing.expectEqual(1, map.memoryStats().unique_pages);
}

fn exerciseAllocations(allocator: std.mem.Allocator) !void {
    const blocks = page_blocks + 1;
    const block: types.BlockId = .{ .value = 0 };
    var map = try init(allocator, blocks);
    defer map.deinit();

    try map.put(block, locationFor(0));
    try map.put(.{ .value = 1 }, locationFor(1));
    try map.put(.{ .value = page_blocks }, locationFor(2));

    var copy = try map.clone(allocator);
    defer copy.deinit();
    try copy.put(block, locationFor(3));

    var discarded = try map.clone(allocator);
    defer discarded.deinit();
    try discarded.discard(block);

    var relocated = try map.clone(allocator);
    defer relocated.deinit();
    try testing.expect(try relocated.compareAndRelocate(block, locationFor(0), locationFor(4)));

    const bytes = try map.encode(allocator);
    defer allocator.free(bytes);
    var restored = try decode(allocator, bytes, blocks, types.default_specimen_segment_bytes);
    defer restored.deinit();

    try testing.expectEqual(map.digest(), restored.digest());
    try testing.expectEqual(locationFor(0), (try restored.get(block)).?);
}

test "allocation failures during cloning, mutation and serialization leak no pages" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAllocations, .{});
}

const Pair = struct {
    flat: BlockMap,
    cow: CowMap,

    fn create(blocks: usize) !Pair {
        var flat = try BlockMap.init(testing.allocator, blocks);
        errdefer flat.deinit();

        return .{ .flat = flat, .cow = try init(testing.allocator, blocks) };
    }

    fn duplicate(self: *const Pair) !Pair {
        var flat = try self.flat.clone(testing.allocator);
        errdefer flat.deinit();

        return .{ .flat = flat, .cow = try self.cow.clone(testing.allocator) };
    }

    fn destroy(self: *Pair) void {
        self.flat.deinit();
        self.cow.deinit();
    }

    fn verify(self: *const Pair) !void {
        var live: usize = 0;
        for (self.flat.entries, 0..) |entry, i| {
            const actual = try self.cow.get(.{ .value = i });
            try testing.expectEqual(entry, actual);
            if (entry != null) live += 1;
        }
        try testing.expectEqual(live, self.cow.memoryStats().live_blocks);
        try testing.expectEqual(self.flat.digest(), self.cow.digest());

        const flat_bytes = try self.flat.encode(testing.allocator);
        defer testing.allocator.free(flat_bytes);
        const cow_bytes = try self.cow.encode(testing.allocator);
        defer testing.allocator.free(cow_bytes);
        try testing.expectEqualSlices(u8, flat_bytes, cow_bytes);
    }

    fn roundTrip(self: *Pair) !void {
        const blocks = self.flat.entries.len;
        const max_bytes = types.default_specimen_segment_bytes;
        const flat_bytes = try self.flat.encode(testing.allocator);
        defer testing.allocator.free(flat_bytes);
        const cow_bytes = try self.cow.encode(testing.allocator);
        defer testing.allocator.free(cow_bytes);

        var restored = try decode(testing.allocator, flat_bytes, blocks, max_bytes);
        errdefer restored.deinit();
        var reference = try BlockMap.decode(testing.allocator, cow_bytes, blocks, max_bytes);
        errdefer reference.deinit();
        try testing.expectEqual(self.flat.digest(), restored.digest());
        try testing.expectEqual(self.flat.digest(), reference.digest());

        self.destroy();
        self.* = .{ .flat = reference, .cow = restored };
    }
};

fn compareWithFlat(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const blocks = 2 * page_blocks + 7;
    const frequent = [_]u64{ 0, 7, page_blocks - 1, page_blocks, 2 * page_blocks, blocks - 1 };

    var roots: [3]Pair = undefined;
    var active: usize = 0;
    defer for (roots[0..active]) |*root| root.destroy();

    for (&roots) |*root| {
        root.* = try Pair.create(blocks);
        active += 1;
    }

    for (0..96) |step| {
        const target = random.uintLessThan(usize, roots.len);
        const pair = &roots[target];
        const block: types.BlockId = .{ .value = if (random.boolean())
            frequent[random.uintLessThan(usize, frequent.len)]
        else
            random.uintLessThan(u64, blocks) };
        const location = locationFor(seed * 1000 + step);

        switch (random.uintLessThan(u8, 10)) {
            0...3 => {
                try pair.flat.put(block, location);
                try pair.cow.put(block, location);
            },

            4 => {
                try pair.flat.discard(block);
                try pair.cow.discard(block);
            },

            5 => {
                const source = (target + 1 + random.uintLessThan(usize, roots.len - 1)) % roots.len;
                const copy = try roots[source].duplicate();
                pair.destroy();
                pair.* = copy;
            },

            6 => {
                pair.flat.clear();
                pair.cow.clear();
            },

            7, 8 => |op| {
                const current = try pair.flat.get(block);
                const expected = if (op == 7) current orelse location else location;
                const matches = current != null and std.meta.eql(current.?, expected);
                if (matches) try pair.flat.put(block, location);
                try testing.expectEqual(matches, try pair.cow.compareAndRelocate(block, expected, location));
            },

            9 => try pair.roundTrip(),
            else => unreachable,
        }

        for (&roots) |*root| try root.verify();
    }
}

test "independently mutated roots match flat maps across clones and checkpoint round trips" {
    for (0..8) |seed| {
        errdefer std.debug.print("map seed {d}\n", .{seed});
        try compareWithFlat(seed);
    }
}

const Sample = struct {
    clone_ns: u64,
    write_ns: u64,
    before_write: usize,
    after_write: usize,
};

fn sample(comptime Map: type, io: std.Io, blocks: usize, count: usize) !Sample {
    var meter = testing.FailingAllocator.init(std.heap.page_allocator, .{});
    const allocator = meter.allocator();

    var map = try Map.init(allocator, blocks);
    defer map.deinit();
    for (0..blocks) |i| try map.put(.{ .value = i }, locationFor(i));

    var copies: [16]Map = undefined;
    var active: usize = 0;
    defer for (copies[0..active]) |*copy| copy.deinit();

    const start = std.Io.Timestamp.now(io, .awake);
    for (copies[0..count]) |*copy| {
        copy.* = try map.clone(allocator);
        active += 1;
    }
    const cloned = std.Io.Timestamp.now(io, .awake);
    const before_write = meter.allocated_bytes - meter.freed_bytes;

    const block: types.BlockId = .{ .value = blocks / 2 };
    const replacement = locationFor(blocks);
    const writing = std.Io.Timestamp.now(io, .awake);
    try map.put(block, replacement);
    const written = std.Io.Timestamp.now(io, .awake);

    if (!std.meta.eql(try map.get(block), @as(?Location, replacement))) return error.WriteMismatch;
    for (copies[0..count]) |*copy| {
        if (!std.meta.eql(try copy.get(block), @as(?Location, locationFor(block.value))))
            return error.CloneMismatch;
    }

    return .{
        .clone_ns = if (count == 0) 0 else @intCast(start.durationTo(cloned).toNanoseconds()),
        .write_ns = @intCast(writing.durationTo(written).toNanoseconds()),
        .before_write = before_write,
        .after_write = meter.allocated_bytes - meter.freed_bytes,
    };
}

fn measure(comptime Map: type, io: std.Io, blocks: usize, count: usize) !void {
    const warmup = try sample(Map, io, blocks, count);
    var clones: [11]u64 = undefined;
    var writes: [11]u64 = undefined;

    for (&clones, &writes) |*clone_ns, *write_ns| {
        const trial = try sample(Map, io, blocks, count);
        if (trial.before_write != warmup.before_write or trial.after_write != warmup.after_write)
            return error.InconsistentMemoryUsage;

        clone_ns.* = trial.clone_ns;
        write_ns.* = trial.write_ns;
    }

    std.mem.sort(u64, &clones, {}, std.sort.asc(u64));
    std.mem.sort(u64, &writes, {}, std.sort.asc(u64));
    std.debug.print("{s} {d} {d} {d} {d} {d} {d}\n", .{
        if (Map == CowMap) "cow" else "flat",
        blocks,
        count,
        warmup.before_write,
        warmup.after_write,
        clones[clones.len / 2],
        writes[writes.len / 2],
    });
}

pub fn main(process: std.process.Init) !void {
    std.debug.print("map blocks clones bytes_after_clone bytes_after_write clone_batch_ns write_ns\n", .{});
    for ([_]usize{ types.default_specimen_blocks, (1 << 30) / types.block_size }) |blocks| {
        for ([_]usize{ 0, 1, 16 }) |count| {
            try measure(BlockMap, process.io, blocks, count);
            try measure(CowMap, process.io, blocks, count);
        }
    }
}
