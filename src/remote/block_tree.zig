const std = @import("std");
const Allocator = std.mem.Allocator;
const Block = @import("../engine/types.zig").Block;
const Format = @import("format.zig");
const Digest = Format.Digest;
const BlockTree = @This();

pub const page_blocks = 64;

pub const Config = struct {
    io: std.Io,
    cache_blocks: ?usize = null,
    spill_dir: ?[]const u8 = null,
};

const Cache = struct {
    const InstallMode = enum { clean, dirty };

    const Slot = struct {
        node: std.DoublyLinkedList.Node,
        id: u64,
        dirty: bool = false,
        data: Block,
    };

    io: std.Io,
    spill: std.Io.File,
    slots: []Slot,
    free: std.DoublyLinkedList = .{},
    lru: std.DoublyLinkedList = .{},
    live: std.AutoHashMapUnmanaged(u64, ?*Slot) = .empty,
    resident: usize = 0,

    fn init(allocator: Allocator, io: std.Io, capacity: usize, spill_dir: ?[]const u8) !Cache {
        const slots = try allocator.alloc(Slot, capacity);
        errdefer allocator.free(slots);

        const dir_path = spill_dir orelse "/tmp";
        if (dir_path.len == 0 or dir_path[0] != '/') return error.InvalidConfig;
        const dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{});
        defer dir.close(io);

        var nonce: [12]u8 = undefined;
        try io.randomSecure(&nonce);
        const name = "millefeuille-spill-".* ++ std.fmt.bytesToHex(nonce, .lower);
        const spill = try dir.createFile(io, &name, .{
            .read = true,
            .exclusive = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        errdefer spill.close(io);
        try dir.deleteFile(io, &name);

        var cache = Cache{ .io = io, .spill = spill, .slots = slots };
        for (slots) |*slot| cache.free.append(&slot.node);
        return cache;
    }

    fn deinit(self: *Cache, allocator: Allocator) void {
        self.spill.close(self.io);
        self.live.deinit(allocator);
        allocator.free(self.slots);
    }

    fn promote(self: *Cache, slot: *Slot) void {
        self.lru.remove(&slot.node);
        self.lru.append(&slot.node);
    }

    fn install(
        self: *Cache,
        id: u64,
        entry: *?*Slot,
        data: *const Block,
        mode: InstallMode,
        evictions: *u64,
    ) !void {
        if (entry.*) |slot| {
            self.promote(slot);
            slot.data = data.*;
            if (mode == .dirty) slot.dirty = true;
            return;
        }

        const slot: *Slot = if (self.free.popFirst()) |node| blk: {
            self.resident += 1;
            break :blk @fieldParentPtr("node", node);
        } else blk: {
            const victim: *Slot = @fieldParentPtr("node", self.lru.first.?);
            if (victim.dirty) {
                const offset = victim.id * @sizeOf(Block);
                try self.spill.writePositionalAll(self.io, &victim.data, offset);
            }

            self.live.getPtr(victim.id).?.* = null;
            self.lru.remove(&victim.node);
            evictions.* += 1;
            break :blk victim;
        };

        slot.id = id;
        slot.dirty = mode == .dirty;
        slot.data = data.*;
        self.lru.append(&slot.node);
        entry.* = slot;
        std.debug.assert(self.resident <= self.slots.len);
    }

    fn remove(self: *Cache, id: u64) bool {
        const entry = self.live.fetchRemove(id) orelse return false;
        if (entry.value) |slot| {
            std.debug.assert(self.resident > 0);
            self.lru.remove(&slot.node);
            self.free.append(&slot.node);
            self.resident -= 1;
        }
        return true;
    }
};

const PageLeaves = struct {
    hashes: [page_blocks]Digest,
    live_count: u8 = 0,
};

allocator: Allocator,
block_count: u64,
blocks: std.AutoHashMapUnmanaged(u64, Block) = .empty,
cache: ?Cache = null,
cache_hits: u64 = 0,
cache_misses: u64 = 0,
cache_evictions: u64 = 0,
leaf_pages: std.AutoHashMapUnmanaged(u64, PageLeaves) = .empty,
page_digests: []Digest,
dirty_pages: std.DynamicBitSetUnmanaged,
zero_block_digest: Digest,
zero_page_digest: Digest,
zero_last_digest: Digest,

pub fn init(allocator: Allocator, block_count: u64, config: Config) !BlockTree {
    if (block_count == 0 or config.cache_blocks == 0) return error.InvalidConfig;

    const page_count = (block_count - 1) / page_blocks + 1;
    const pages = try allocator.alloc(Digest, page_count);
    errdefer allocator.free(pages);

    const zero_block = Format.digest(&Format.zero);
    const leaves: [page_blocks]Digest = @splat(zero_block);
    const zero_page = Format.digest(std.mem.sliceAsBytes(&leaves));
    @memset(pages, zero_page);

    const tail = block_count % page_blocks;
    if (tail != 0) pages[page_count - 1] = Format.digest(std.mem.sliceAsBytes(leaves[0..tail]));

    var dirty = try std.DynamicBitSetUnmanaged.initEmpty(allocator, page_count);
    errdefer dirty.deinit(allocator);

    const cache = if (config.cache_blocks) |limit|
        try Cache.init(allocator, config.io, @min(limit, block_count), config.spill_dir)
    else
        null;

    return .{
        .allocator = allocator,
        .block_count = block_count,
        .page_digests = pages,
        .dirty_pages = dirty,
        .cache = cache,
        .zero_block_digest = zero_block,
        .zero_page_digest = zero_page,
        .zero_last_digest = pages[page_count - 1],
    };
}

pub fn deinit(self: *BlockTree) void {
    if (self.cache) |*cache| cache.deinit(self.allocator);
    self.blocks.deinit(self.allocator);
    self.leaf_pages.deinit(self.allocator);
    self.allocator.free(self.page_digests);
    self.dirty_pages.deinit(self.allocator);
}

fn readSpill(self: *const BlockTree, block_id: u64, out: *Block) !void {
    const cache = &self.cache.?;
    const len = try cache.spill.readPositionalAll(cache.io, out, block_id * @sizeOf(Block));
    if (len != out.len) return error.Corrupt;

    const leaves = self.leaf_pages.getPtr(block_id / page_blocks).?;
    try Format.verify(out, leaves.hashes[block_id % page_blocks]);
}

pub fn readNoPromote(self: *const BlockTree, block_id: u64, out: *Block) !void {
    std.debug.assert(block_id < self.block_count);
    if (self.cache) |*cache| {
        if (cache.live.get(block_id)) |resident| {
            const slot = resident orelse return self.readSpill(block_id, out);
            out.* = slot.data;
        } else out.* = Format.zero;
    } else {
        out.* = if (self.blocks.getPtr(block_id)) |block| block.* else Format.zero;
    }
}

pub fn read(self: *BlockTree, block_id: u64, out: *Block) !void {
    std.debug.assert(block_id < self.block_count);
    const cache = if (self.cache) |*cache| cache else return self.readNoPromote(block_id, out);
    const entry = cache.live.getPtr(block_id) orelse {
        out.* = Format.zero;
        return;
    };

    if (entry.*) |slot| {
        self.cache_hits += 1;
        cache.promote(slot);
        out.* = slot.data;
    } else {
        self.cache_misses += 1;
        try self.readSpill(block_id, out);
        try cache.install(block_id, entry, out, .clean, &self.cache_evictions);
    }
}

fn store(self: *BlockTree, id: u64, data: *const Block) !bool {
    if (self.cache) |*cache| {
        const entry = try cache.live.getOrPut(self.allocator, id);
        if (!entry.found_existing) entry.value_ptr.* = null;
        errdefer if (!entry.found_existing) cache.live.removeByPtr(entry.key_ptr);

        try cache.install(id, entry.value_ptr, data, .dirty, &self.cache_evictions);
        return !entry.found_existing;
    }

    const entry = try self.blocks.getOrPut(self.allocator, id);
    entry.value_ptr.* = data.*;
    return !entry.found_existing;
}

pub fn set(self: *BlockTree, block_id: u64, data: *const Block) !void {
    std.debug.assert(block_id < self.block_count);
    if (std.mem.allEqual(u8, data, 0)) return self.clear(block_id);

    const page = block_id / page_blocks;
    const entry = try self.leaf_pages.getOrPut(self.allocator, page);
    errdefer if (!entry.found_existing) self.leaf_pages.removeByPtr(entry.key_ptr);

    const inserted = try self.store(block_id, data);
    const leaves = entry.value_ptr;
    if (!entry.found_existing) leaves.* = .{ .hashes = @splat(self.zero_block_digest) };
    if (inserted) leaves.live_count += 1;
    std.debug.assert(leaves.live_count <= page_blocks);
    std.debug.assert(self.liveCount() <= self.block_count);
    std.debug.assert(self.residentCount() <= self.liveCount());

    leaves.hashes[block_id % page_blocks] = Format.digest(data);
    self.dirty_pages.set(page);
}

pub fn clear(self: *BlockTree, block_id: u64) void {
    std.debug.assert(block_id < self.block_count);
    const removed = if (self.cache) |*cache|
        cache.remove(block_id)
    else
        self.blocks.remove(block_id);
    if (!removed) return;

    const page = block_id / page_blocks;
    const leaves = self.leaf_pages.getPtr(page).?;
    std.debug.assert(leaves.live_count > 0);
    leaves.live_count -= 1;
    if (leaves.live_count == 0) {
        _ = self.leaf_pages.remove(page);
    } else {
        leaves.hashes[block_id % page_blocks] = self.zero_block_digest;
    }
    self.dirty_pages.set(page);
}

fn pageDigest(self: *const BlockTree, page: usize) Digest {
    const leaves = self.leaf_pages.getPtr(page) orelse {
        const is_last = page == self.page_digests.len - 1;
        return if (is_last) self.zero_last_digest else self.zero_page_digest;
    };

    const len = @min(page_blocks, self.block_count - page * page_blocks);
    return Format.digest(std.mem.sliceAsBytes(leaves.hashes[0..len]));
}

pub fn logicalDigest(self: *BlockTree) Digest {
    var dirty = self.dirty_pages.iterator(.{});
    while (dirty.next()) |page| self.page_digests[page] = self.pageDigest(page);
    self.dirty_pages.unsetAll();

    var count: [8]u8 = undefined;
    std.mem.writeInt(u64, &count, self.block_count, .little);

    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update("MFRT");
    hash.update(&count);
    hash.update(std.mem.sliceAsBytes(self.page_digests));

    var result: Digest = undefined;
    hash.final(&result);
    return result;
}

pub fn reserveLive(self: *BlockTree, count: u64) !void {
    const capacity = std.math.cast(u32, count) orelse return error.OutOfMemory;
    if (self.cache) |*cache| {
        try cache.live.ensureTotalCapacity(self.allocator, capacity);
    } else {
        try self.blocks.ensureTotalCapacity(self.allocator, capacity);
    }
}

pub fn liveCount(self: *const BlockTree) usize {
    return if (self.cache) |*cache| cache.live.count() else self.blocks.count();
}

pub fn residentCount(self: *const BlockTree) usize {
    return if (self.cache) |*cache| cache.resident else self.blocks.count();
}

pub fn sortedLiveIds(self: *const BlockTree, allocator: Allocator) ![]u64 {
    const ids = try allocator.alloc(u64, self.liveCount());
    if (self.cache) |*cache| {
        var keys = cache.live.keyIterator();
        for (ids) |*id| id.* = keys.next().?.*;
    } else {
        var keys = self.blocks.keyIterator();
        for (ids) |*id| id.* = keys.next().?.*;
    }

    std.mem.sort(u64, ids, {}, std.sort.asc(u64));
    return ids;
}
