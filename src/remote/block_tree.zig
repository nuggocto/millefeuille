const std = @import("std");
const Allocator = std.mem.Allocator;
const Block = @import("../engine/types.zig").Block;
const Format = @import("format.zig");
const Digest = Format.Digest;
const BlockTree = @This();

pub const page_blocks = 64;

const PageLeaves = struct {
    hashes: [page_blocks]Digest,
    live_count: u8 = 0,
};

allocator: Allocator,
block_count: u64,
blocks: std.AutoHashMapUnmanaged(u64, Block) = .empty,
leaf_pages: std.AutoHashMapUnmanaged(u64, PageLeaves) = .empty,
page_digests: []Digest,
dirty_pages: std.DynamicBitSetUnmanaged,
zero_block_digest: Digest,
zero_page_digest: Digest,
zero_last_digest: Digest,

pub fn init(allocator: Allocator, block_count: u64) !BlockTree {
    if (block_count == 0) return error.InvalidConfig;

    const page_count = (block_count - 1) / page_blocks + 1;
    const pages = try allocator.alloc(Digest, page_count);
    errdefer allocator.free(pages);

    const zero_block = Format.digest(&Format.zero);
    const leaves: [page_blocks]Digest = @splat(zero_block);
    const zero_page = Format.digest(std.mem.sliceAsBytes(&leaves));
    @memset(pages, zero_page);

    const tail = block_count % page_blocks;
    if (tail != 0) pages[page_count - 1] = Format.digest(std.mem.sliceAsBytes(leaves[0..tail]));

    return .{
        .allocator = allocator,
        .block_count = block_count,
        .page_digests = pages,
        .dirty_pages = try .initEmpty(allocator, page_count),
        .zero_block_digest = zero_block,
        .zero_page_digest = zero_page,
        .zero_last_digest = pages[page_count - 1],
    };
}

pub fn deinit(self: *BlockTree) void {
    self.blocks.deinit(self.allocator);
    self.leaf_pages.deinit(self.allocator);
    self.allocator.free(self.page_digests);
    self.dirty_pages.deinit(self.allocator);
}

pub fn read(self: *const BlockTree, block_id: u64, out: *Block) void {
    std.debug.assert(block_id < self.block_count);
    out.* = if (self.blocks.getPtr(block_id)) |block| block.* else Format.zero;
}

pub fn set(self: *BlockTree, block_id: u64, data: *const Block) !void {
    std.debug.assert(block_id < self.block_count);
    if (std.mem.allEqual(u8, data, 0)) return self.clear(block_id);

    const page = block_id / page_blocks;
    const block = try self.blocks.getOrPut(self.allocator, block_id);
    errdefer if (!block.found_existing) self.blocks.removeByPtr(block.key_ptr);

    const entry = try self.leaf_pages.getOrPut(self.allocator, page);
    const leaves = entry.value_ptr;
    if (!entry.found_existing) leaves.* = .{ .hashes = @splat(self.zero_block_digest) };
    if (!block.found_existing) leaves.live_count += 1;

    block.value_ptr.* = data.*;
    leaves.hashes[block_id % page_blocks] = Format.digest(data);
    self.dirty_pages.set(page);
}

pub fn clear(self: *BlockTree, block_id: u64) void {
    std.debug.assert(block_id < self.block_count);
    if (!self.blocks.remove(block_id)) return;

    const page = block_id / page_blocks;
    const leaves = self.leaf_pages.getPtr(page).?;
    leaves.live_count -= 1;
    if (leaves.live_count == 0) {
        _ = self.leaf_pages.remove(page);
    } else {
        leaves.hashes[block_id % page_blocks] = self.zero_block_digest;
    }
    self.dirty_pages.set(page);
}

fn pageDigest(self: *const BlockTree, page: usize) Digest {
    const leaves = self.leaf_pages.getPtr(page) orelse
        return if (page == self.page_digests.len - 1) self.zero_last_digest else self.zero_page_digest;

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

pub fn liveCount(self: *const BlockTree) usize {
    return self.blocks.count();
}

pub fn sortedLiveIds(self: *const BlockTree, allocator: Allocator) ![]u64 {
    const ids = try allocator.alloc(u64, self.liveCount());
    var keys = self.blocks.keyIterator();
    for (ids) |*id| id.* = keys.next().?.*;

    std.mem.sort(u64, ids, {}, std.sort.asc(u64));
    return ids;
}
