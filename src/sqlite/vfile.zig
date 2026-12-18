const std = @import("std");
const mf = @import("millefeuille");
const Remote = mf.Remote;
const Block = Remote.Block;
const block_size = @sizeOf(Block);
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const Files = @This();

pub const max_name = 255;
pub const Handle = u8;
pub const OpenMode = enum { existing, create };
pub const DeleteSync = enum { deferred, sync_dir };
pub const ReleaseMode = enum { keep, delete_on_close };

const slots = 8;
const header_size = 16;
const entry_size = 1 + max_name + 8;
const max_staged_blocks = 64;

comptime {
    std.debug.assert(block_size == 4096);
    std.debug.assert(header_size == 16);
    std.debug.assert(entry_size == 264);
}

const Entry = struct {
    name: [max_name]u8 = @splat(0),
    len: u8 = 0,
    size: u64 = 0,
    blocks: std.ArrayList(u32) = .empty,
    open_count: u32 = 0,
    unlinked: bool = false,
    generation: u32 = 0,

    pub fn path(self: *const Entry) []const u8 {
        return self.name[0..self.len];
    }

    fn visible(self: *const Entry) bool {
        return self.len != 0 and !self.unlinked;
    }
};

remote: *Remote,
entries: [slots]Entry = @splat(.{}),
metadata: []Block,
metadata_end: usize = 0,
metadata_changed: []bool,
used: []bool,
staged: std.AutoHashMapUnmanaged(u32, ?Block) = .empty,
staged_order: std.ArrayList(u32) = .empty,
free_count: usize,
next_free: usize,
dirty: bool = false,
failed: bool = false,

pub fn init(remote: *Remote) !Files {
    const count = remote.config.block_count;
    if (count > std.math.maxInt(u32)) return error.OutOfBounds;

    const bytes = header_size + slots * entry_size + count * 4 + 4;
    const reserved = blockCount(bytes);
    if (reserved >= count) return error.OutOfBounds;

    const metadata = try remote.allocator.alloc(Block, reserved);
    errdefer remote.allocator.free(metadata);

    const changed = try remote.allocator.alloc(bool, reserved);
    errdefer remote.allocator.free(changed);

    const used = try remote.allocator.alloc(bool, count);
    @memset(used[0..reserved], true);
    @memset(used[reserved..], false);

    var self: Files = .{
        .remote = remote,
        .metadata = metadata,
        .metadata_changed = changed,
        .used = used,
        .free_count = count - reserved,
        .next_free = reserved,
    };
    errdefer self.releaseEntries();

    if (remote.accepted_seq == 0) {
        @memset(std.mem.sliceAsBytes(metadata), 0);
        self.dirty = true;
        try self.sync();
    } else {
        for (metadata, 0..) |*block, i| try remote.read(i, block);
        try self.decode(std.mem.sliceAsBytes(metadata));
    }

    std.debug.assert(self.free_count <= self.used.len);
    return self;
}

fn releaseEntries(self: *Files) void {
    for (&self.entries) |*entry| entry.blocks.deinit(self.remote.allocator);
    self.staged.deinit(self.remote.allocator);
    self.staged_order.deinit(self.remote.allocator);
    self.remote.allocator.free(self.used);
}

pub fn deinit(self: *Files) void {
    self.releaseEntries();
    self.remote.allocator.free(self.metadata_changed);
    self.remote.allocator.free(self.metadata);
}

fn blockCount(size: u64) usize {
    return size / block_size + @as(u64, @intFromBool(size % block_size != 0));
}

fn decode(self: *Files, bytes: []const u8) !void {
    const end = bytes.len - 4;
    const stored_crc = std.mem.readInt(u32, bytes[end..][0..4], .little);
    if (stored_crc != Crc32c.hash(bytes[0..end])) return error.Corrupt;
    if (!std.mem.eql(u8, bytes[0..4], "MFSF")) return error.Corrupt;
    if (std.mem.readInt(u16, bytes[4..6], .little) != 1) return error.Corrupt;
    if (std.mem.readInt(u16, bytes[6..8], .little) != slots) return error.Corrupt;
    if (std.mem.readInt(u64, bytes[8..16], .little) != self.used.len) return error.Corrupt;

    var cursor: usize = header_size;
    for (&self.entries) |*entry| {
        const len = bytes[cursor];
        const path = bytes[cursor + 1 ..][0..len];
        const size_at = cursor + 1 + max_name;
        if (!std.mem.allEqual(u8, bytes[cursor + 1 + len .. size_at], 0)) return error.Corrupt;

        const size = std.mem.readInt(u64, bytes[size_at..][0..8], .little);
        cursor += entry_size;

        if (len == 0) {
            if (size != 0) return error.Corrupt;
            continue;
        }
        if (std.mem.findScalar(u8, path, 0) != null) return error.Corrupt;
        if (self.exists(path)) return error.Corrupt;

        entry.len = len;
        @memcpy(entry.name[0..len], path);
        entry.size = size;

        const count = blockCount(size);
        if (count > self.free_count) return error.Corrupt;

        for (try entry.blocks.addManyAsSlice(self.remote.allocator, count)) |*id| {
            id.* = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
            if (id.* >= self.used.len or self.used[id.*]) return error.Corrupt;
            self.used[id.*] = true;
            cursor += 4;
        }
        self.free_count -= count;
        std.debug.assert(entry.blocks.items.len == blockCount(entry.size));
    }

    if (!std.mem.allEqual(u8, bytes[cursor..end], 0)) return error.Corrupt;
    self.metadata_end = cursor;
}

fn updateMetadata(self: *Files, offset: usize, data: []const u8) void {
    var done: usize = 0;
    while (done < data.len) {
        const index = (offset + done) / block_size;
        const start = (offset + done) % block_size;
        const n = @min(block_size - start, data.len - done);
        const dest = self.metadata[index][start..][0..n];
        const src = data[done..][0..n];
        if (!std.mem.eql(u8, dest, src)) {
            @memcpy(dest, src);
            self.metadata_changed[index] = true;
        }
        done += n;
    }
}

fn readBlock(self: *Files, id: u32, out: *Block) !void {
    if (self.staged.getPtr(id)) |pending| {
        if (pending.*) |*block| {
            out.* = block.*;
        } else {
            @memset(out, 0);
        }
        return;
    }
    try self.remote.read(id, out);
}

fn stageBlock(self: *Files, id: u32, data: ?*const Block) !void {
    const allocator = self.remote.allocator;
    const value: ?Block = if (data) |block| block.* else null;
    if (self.staged.getPtr(id)) |existing| {
        existing.* = value;
        return;
    }

    if (self.staged_order.items.len >= max_staged_blocks) {
        try self.flushStaged();
    }

    try self.staged_order.ensureUnusedCapacity(allocator, 1);
    try self.staged.put(allocator, id, value);
    self.staged_order.appendAssumeCapacity(id);
    std.debug.assert(self.staged_order.items.len == self.staged.count());
    std.debug.assert(self.staged_order.items.len <= max_staged_blocks);
}

fn flushStaged(self: *Files) !void {
    std.debug.assert(self.staged_order.items.len == self.staged.count());
    if (self.staged_order.items.len == 0) return;

    errdefer self.failed = true;
    for (self.staged_order.items) |id| {
        const value = self.staged.getPtr(id).?;
        if (value.*) |*block| {
            _ = try self.remote.write(id, block);
        } else {
            _ = try self.remote.discard(id);
        }
    }

    self.staged.clearRetainingCapacity();
    self.staged_order.clearRetainingCapacity();
    std.debug.assert(self.staged.count() == 0);
}

fn persist(self: *Files) !void {
    if (!self.dirty) return;

    @memset(self.metadata_changed, false);

    var header: [header_size]u8 = undefined;
    @memcpy(header[0..4], "MFSF");
    std.mem.writeInt(u16, header[4..6], 1, .little);
    std.mem.writeInt(u16, header[6..8], slots, .little);
    std.mem.writeInt(u64, header[8..16], self.used.len, .little);
    self.updateMetadata(0, &header);

    var cursor: usize = header_size;
    for (&self.entries) |*entry| {
        var encoded: [entry_size]u8 = @splat(0);
        if (entry.visible()) {
            encoded[0] = entry.len;
            @memcpy(encoded[1..][0..entry.len], entry.path());
            std.mem.writeInt(u64, encoded[1 + max_name ..], entry.size, .little);
        }
        self.updateMetadata(cursor, &encoded);
        cursor += entry_size;

        if (entry.visible()) {
            if (comptime @import("builtin").cpu.arch.endian() != .little)
                @compileError("The SQLite block ID array requires little-endian u32 values");
            const ids = std.mem.sliceAsBytes(entry.blocks.items);
            self.updateMetadata(cursor, ids);
            cursor += ids.len;
        }
    }

    const zero: Block = @splat(0);
    var tail = cursor;
    while (tail < self.metadata_end) {
        const n = @min(block_size, self.metadata_end - tail);
        self.updateMetadata(tail, zero[0..n]);
        tail += n;
    }
    self.metadata_end = cursor;

    const bytes = std.mem.sliceAsBytes(self.metadata);
    const end = bytes.len - 4;
    var checksum: [4]u8 = undefined;
    std.mem.writeInt(u32, &checksum, Crc32c.hash(bytes[0..end]), .little);
    self.updateMetadata(end, &checksum);

    for (self.metadata, self.metadata_changed, 0..) |*block, changed, i| {
        if (changed) _ = try self.remote.write(i, block);
    }

    self.dirty = false;
}

fn find(self: *const Files, name: []const u8) ?Handle {
    for (&self.entries, 0..) |*entry, i| {
        if (entry.visible() and std.mem.eql(u8, entry.path(), name)) return @intCast(i);
    }
    return null;
}

pub fn exists(self: *const Files, name: []const u8) bool {
    return self.find(name) != null;
}

pub fn open(self: *Files, name: []const u8, mode: OpenMode) !Handle {
    if (self.failed) return error.RecoveryRequired;
    if (name.len == 0 or name.len > max_name) return error.InvalidName;
    if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidName;
    if (self.find(name)) |handle| return handle;
    if (mode == .existing) return error.FileNotFound;

    for (&self.entries, 0..) |*entry, i| {
        if (entry.len != 0 or entry.open_count != 0) continue;

        entry.len = @intCast(name.len);
        entry.unlinked = false;
        entry.generation +%= 1;
        @memcpy(entry.name[0..name.len], name);
        self.dirty = true;
        return @intCast(i);
    }

    return error.NoSpaceLeft;
}

pub fn acquireHandle(self: *Files, handle: Handle) u32 {
    std.debug.assert(handle < slots);
    const entry = &self.entries[handle];
    entry.open_count += 1;
    return entry.generation;
}

pub fn releaseHandle(self: *Files, handle: Handle, generation: u32, mode: ReleaseMode) !void {
    std.debug.assert(handle < slots);
    const entry = &self.entries[handle];
    if (entry.generation != generation or entry.open_count == 0) return;

    entry.open_count -= 1;
    if (mode == .delete_on_close) entry.unlinked = true;

    if (entry.open_count == 0 and entry.unlinked and !self.failed) {
        try self.truncate(handle, 0);
        entry.len = 0;
        entry.unlinked = false;
        self.dirty = true;
    }
}

pub fn fileSize(self: *const Files, handle: Handle) u64 {
    std.debug.assert(handle < slots);
    return self.entries[handle].size;
}

pub fn read(self: *Files, handle: Handle, offset: u64, dest: []u8) !usize {
    if (self.failed) return error.RecoveryRequired;
    std.debug.assert(handle < slots);

    const entry = &self.entries[handle];
    std.debug.assert(entry.blocks.items.len == blockCount(entry.size));

    const len = @min(dest.len, entry.size -| offset);
    @memset(dest[len..], 0);

    var done: usize = 0;
    while (done < len) {
        const position = offset + done;
        const start = position % block_size;
        const n = @min(len - done, block_size - start);
        var block: Block = undefined;
        try self.readBlock(entry.blocks.items[position / block_size], &block);
        @memcpy(dest[done..][0..n], block[start..][0..n]);
        done += n;
    }

    return len;
}

fn grow(self: *Files, entry: *Entry, size: u64, zero_blocks: usize) !void {
    const needed = blockCount(size) - entry.blocks.items.len;
    if (needed > self.free_count) return error.NoSpaceLeft;

    try entry.blocks.ensureUnusedCapacity(self.remote.allocator, needed);

    errdefer self.failed = true;
    for (0..needed) |_| {
        while (self.used[self.next_free]) self.next_free += 1;
        if (entry.blocks.items.len < zero_blocks) {
            var block: Block = undefined;
            try self.readBlock(@intCast(self.next_free), &block);
            if (!std.mem.allEqual(u8, &block, 0)) {
                try self.stageBlock(@intCast(self.next_free), null);
            }
        }
        self.used[self.next_free] = true;
        entry.blocks.appendAssumeCapacity(@intCast(self.next_free));
        self.next_free += 1;
    }

    self.free_count -= needed;
    entry.size = size;
    self.dirty = true;
    std.debug.assert(entry.blocks.items.len == blockCount(entry.size));
}

pub fn write(self: *Files, handle: Handle, offset: u64, src: []const u8) !void {
    if (self.failed) return error.RecoveryRequired;
    std.debug.assert(handle < slots);
    if (src.len == 0) return;

    const end = std.math.add(u64, offset, src.len) catch return error.OutOfBounds;
    const entry = &self.entries[handle];
    const previous_blocks = entry.blocks.items.len;
    if (end > entry.size) try self.grow(entry, end, offset / block_size);

    errdefer self.failed = true;
    var done: usize = 0;

    while (done < src.len) {
        const position = offset + done;
        const start = position % block_size;
        const n = @min(src.len - done, block_size - start);
        const id = entry.blocks.items[position / block_size];

        var block: Block = undefined;
        if (n != block_size) {
            if (position / block_size < previous_blocks) {
                try self.readBlock(id, &block);
            } else {
                @memset(&block, 0);
            }
        }

        @memcpy(block[start..][0..n], src[done..][0..n]);
        try self.stageBlock(id, &block);
        done += n;
    }
}

pub fn truncate(self: *Files, handle: Handle, size: u64) !void {
    if (self.failed) return error.RecoveryRequired;
    std.debug.assert(handle < slots);

    const entry = &self.entries[handle];
    if (size >= entry.size) return self.grow(entry, size, blockCount(size));

    errdefer self.failed = true;
    const keep = blockCount(size);
    if (size % block_size != 0) {
        const id = entry.blocks.items[keep - 1];
        var block: Block = undefined;
        try self.readBlock(id, &block);
        @memset(block[size % block_size ..], 0);
        try self.stageBlock(id, &block);
    }

    for (entry.blocks.items[keep..]) |id| {
        try self.stageBlock(id, null);
        self.used[id] = false;
        self.next_free = @min(self.next_free, id);
        self.free_count += 1;
    }

    entry.blocks.shrinkRetainingCapacity(keep);
    entry.size = size;
    self.dirty = true;
    std.debug.assert(entry.blocks.items.len == blockCount(entry.size));
    std.debug.assert(self.free_count <= self.used.len);
}

pub fn delete(self: *Files, name: []const u8, sync_mode: DeleteSync) !void {
    if (self.failed) return error.RecoveryRequired;

    const handle = self.find(name) orelse return error.FileNotFound;
    const entry = &self.entries[handle];
    if (entry.open_count > 0) {
        entry.unlinked = true;
    } else {
        try self.truncate(handle, 0);
        entry.len = 0;
        entry.unlinked = false;
    }
    self.dirty = true;

    if (sync_mode == .sync_dir) try self.sync();
}

pub fn sync(self: *Files) !void {
    if (self.failed) return error.RecoveryRequired;
    errdefer self.failed = true;
    try self.flushStaged();
    try self.persist();
    _ = try self.remote.flush();
}
