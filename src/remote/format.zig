const std = @import("std");
const Allocator = std.mem.Allocator;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const BlockTree = @import("block_tree.zig");
const Block = @import("../engine/types.zig").Block;

pub const Digest = [32]u8;
pub const zero: Block = @splat(0);
const version = 3;

comptime {
    std.debug.assert(@sizeOf(Block) == 4096);
    std.debug.assert(@sizeOf(Digest) == 32);
}

pub fn digest(data: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.Blake3.hash(data, &result, .{});
    return result;
}

pub fn verify(data: []const u8, expected: Digest) !void {
    if (!std.mem.eql(u8, &digest(data), &expected)) return error.Corrupt;
}

pub const Key = struct {
    buffer: [96]u8 = undefined,
    len: u16 = 0,

    pub fn slice(self: *const Key) []const u8 {
        return self.buffer[0..self.len];
    }

    fn print(comptime fmt: []const u8, args: anytype) Key {
        var key: Key = .{};
        const value = std.fmt.bufPrint(&key.buffer, fmt, args) catch unreachable;
        key.len = @intCast(value.len);
        return key;
    }

    pub fn base(seq: u64, hash: Digest) Key {
        return print("base-{d}-{x}", .{ seq, hash[0..16] });
    }

    pub fn delta(start: u64, end: u64, hash: Digest) Key {
        return print("delta-{d}-{d}-{x}", .{ start, end, hash[0..16] });
    }

    fn check(self: *const Key, expected: Key) !void {
        if (!std.mem.eql(u8, self.slice(), expected.slice())) return error.Corrupt;
    }
};

const Frame = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn start(self: *Frame, magic: *const [4]u8) !void {
        try self.add(magic);
        try self.int(u16, version);
    }

    fn add(self: *Frame, bytes: []const u8) !void {
        try self.bytes.appendSlice(self.allocator, bytes);
    }

    fn int(self: *Frame, comptime T: type, value: T) !void {
        const bytes = try self.bytes.addManyAsArray(self.allocator, @sizeOf(T));
        std.mem.writeInt(T, bytes, value, .little);
    }

    fn key(self: *Frame, name: Key) !void {
        try self.int(u16, name.len);
        try self.add(name.slice());
    }

    fn ref(self: *Frame, object: Ref) !void {
        try self.key(object.key);
        try self.add(&object.digest);
        try self.int(u64, object.byte_len);
    }

    fn finish(self: *Frame) ![]u8 {
        try self.int(u32, Crc32c.hash(self.bytes.items));
        return self.bytes.toOwnedSlice(self.allocator);
    }

    fn deinit(self: *Frame) void {
        self.bytes.deinit(self.allocator);
    }
};

const Cursor = struct {
    rest: []const u8,

    fn init(data: []const u8, magic: *const [4]u8) !Cursor {
        if (data.len < 10 or !std.mem.startsWith(u8, data, magic)) return error.Corrupt;
        if (std.mem.readInt(u16, data[4..6], .little) != version) return error.Corrupt;

        const end = data.len - 4;
        const stored_crc = std.mem.readInt(u32, data[end..][0..4], .little);
        if (Crc32c.hash(data[0..end]) != stored_crc) return error.Corrupt;
        return .{ .rest = data[6..end] };
    }

    fn take(self: *Cursor, comptime n: usize) !*const [n]u8 {
        if (self.rest.len < n) return error.Corrupt;

        const result = self.rest[0..n];
        self.rest = self.rest[n..];
        return result;
    }

    fn int(self: *Cursor, comptime T: type) !T {
        return std.mem.readInt(T, try self.take(@sizeOf(T)), .little);
    }

    fn key(self: *Cursor) !Key {
        var name = Key{ .len = try self.int(u16) };
        if (name.len > name.buffer.len or name.len > self.rest.len) return error.Corrupt;

        @memcpy(name.buffer[0..name.len], self.rest[0..name.len]);
        self.rest = self.rest[name.len..];
        return name;
    }

    fn ref(self: *Cursor) !Ref {
        const result = Ref{
            .key = try self.key(),
            .digest = (try self.take(32)).*,
            .byte_len = try self.int(u64),
        };
        if (result.byte_len == 0) return error.Corrupt;
        return result;
    }

    fn finish(self: Cursor) !void {
        if (self.rest.len != 0) return error.Corrupt;
    }
};

pub const State = enum(u8) { vacant = 0, occupied = 1 };

pub const Head = struct {
    volume_id: u64,
    block_count: u64,
    write_epoch: u64,
    state: State,
    owner_id: u64,
    commit_seq: u64 = 0,
    last_op_id: u64 = 0,
    commit_epoch: u64 = 0,
    logical_digest: Digest,
    base_ref: ?Ref = null,
    deltas: []const Delta = &.{},

    pub fn encode(self: *const Head, allocator: Allocator) ![]u8 {
        var total: usize = 6 + 7 * 8 + 1 + 32 + 1 + 8 + 4;
        if (self.base_ref) |base| total += 2 + base.key.len + 32 + 8;
        for (self.deltas) |delta| {
            total += 16 + 1;
            switch (delta.payload) {
                .external => |object| total += 2 + object.key.len + 32 + 8,
                .inline_data => |bytes| total += 8 + bytes.len,
            }
        }

        var frame = Frame{ .allocator = allocator };
        defer frame.deinit();
        try frame.bytes.ensureTotalCapacityPrecise(allocator, total);

        try frame.start("MFRH");
        try frame.int(u64, self.volume_id);
        try frame.int(u64, self.block_count);
        try frame.int(u64, self.write_epoch);
        try frame.int(u8, @backingInt(self.state));
        try frame.int(u64, self.owner_id);
        try frame.int(u64, self.commit_seq);
        try frame.int(u64, self.last_op_id);
        try frame.int(u64, self.commit_epoch);
        try frame.add(&self.logical_digest);
        try frame.int(u8, @intFromBool(self.base_ref != null));
        if (self.base_ref) |base| try frame.ref(base);

        try frame.int(u64, self.deltas.len);
        for (self.deltas) |delta| {
            try frame.int(u64, delta.seq_start);
            try frame.int(u64, delta.seq_end);
            try frame.int(u8, @backingInt(std.meta.activeTag(delta.payload)));
            switch (delta.payload) {
                .external => |object| try frame.ref(object),
                .inline_data => |bytes| {
                    try frame.int(u64, bytes.len);
                    try frame.add(bytes);
                },
            }
        }
        return frame.finish();
    }

    pub fn decode(allocator: Allocator, data: []const u8) !Head {
        var reader = try Cursor.init(data, "MFRH");
        var head = Head{
            .volume_id = try reader.int(u64),
            .block_count = try reader.int(u64),
            .write_epoch = try reader.int(u64),
            .state = switch (try reader.int(u8)) {
                0 => .vacant,
                1 => .occupied,
                else => return error.Corrupt,
            },
            .owner_id = try reader.int(u64),
            .commit_seq = try reader.int(u64),
            .last_op_id = try reader.int(u64),
            .commit_epoch = try reader.int(u64),
            .logical_digest = (try reader.take(32)).*,
            .base_ref = switch (try reader.int(u8)) {
                0 => null,
                1 => try reader.ref(),
                else => return error.Corrupt,
            },
        };
        const count = try reader.int(u64);
        if (head.block_count == 0 or head.write_epoch == 0) return error.Corrupt;
        if (head.state == .vacant and head.owner_id != 0) return error.Corrupt;

        if (head.commit_seq == 0) {
            if (head.last_op_id != 0) return error.Corrupt;
            if (head.commit_epoch != 0) return error.Corrupt;
            if (head.base_ref != null) return error.Corrupt;
            if (count != 0) return error.Corrupt;
            try reader.finish();
            return head;
        }

        if (head.last_op_id == 0) return error.Corrupt;
        if (head.commit_epoch == 0 or head.commit_epoch > head.write_epoch) return error.Corrupt;

        const min_delta_bytes = 16 + 1 + 8;
        if (count > head.commit_seq or count > reader.rest.len / min_delta_bytes) {
            return error.Corrupt;
        }

        const deltas = try allocator.alloc(Delta, count);
        errdefer allocator.free(deltas);

        var initialized: usize = 0;
        errdefer for (deltas[0..initialized]) |delta| delta.deinit(allocator);

        var seq: u64 = 0;
        var epoch: u64 = 0;
        for (deltas, 0..) |*delta, index| {
            const start = try reader.int(u64);
            const end = try reader.int(u64);
            if (start == 0 or start > end or end > head.commit_seq) return error.Corrupt;
            if (index == 0 and head.base_ref != null) seq = start - 1;
            if (start - 1 != seq) return error.Corrupt;

            delta.* = .{ .seq_start = start, .seq_end = end, .payload = undefined };

            switch (try reader.int(u8)) {
                @backingInt(Delta.Tag.external) => {
                    const object = try reader.ref();
                    try object.key.check(.delta(start, end, object.digest));
                    delta.payload = .{ .external = object };
                },

                @backingInt(Delta.Tag.inline_data) => {
                    const len = try reader.int(u64);
                    if (len == 0 or len > reader.rest.len) return error.Corrupt;

                    const bytes = reader.rest[0..len];
                    reader.rest = reader.rest[len..];
                    delta.payload = .{ .inline_data = bytes };
                    epoch = try applyDelta(bytes, &head, delta, epoch, null);
                    delta.payload = .{ .inline_data = try allocator.dupe(u8, bytes) };
                },

                else => return error.Corrupt,
            }

            initialized += 1;
            seq = end;
        }

        try reader.finish();

        head.deltas = deltas;
        if (count != 0 and seq != head.commit_seq) return error.Corrupt;
        if (head.base_ref) |base| {
            if (head.baseSeq() == 0) return error.Corrupt;
            try base.key.check(.base(head.baseSeq(), base.digest));
        } else if (count == 0) return error.Corrupt;
        return head;
    }

    pub fn baseSeq(self: *const Head) u64 {
        std.debug.assert(self.deltas.len == 0 or self.deltas[0].seq_start > 0);
        return if (self.deltas.len == 0) self.commit_seq else self.deltas[0].seq_start - 1;
    }

    pub fn clone(self: *const Head, allocator: Allocator) !Head {
        var copy = self.*;
        const deltas = try allocator.dupe(Delta, self.deltas);
        errdefer allocator.free(deltas);

        for (deltas, 0..) |*delta, index| {
            if (delta.payload == .inline_data) {
                errdefer for (deltas[0..index]) |prior| prior.deinit(allocator);
                delta.payload.inline_data = try allocator.dupe(u8, delta.payload.inline_data);
            }
        }
        copy.deltas = deltas;
        return copy;
    }

    pub fn deinit(self: *const Head, allocator: Allocator) void {
        for (self.deltas) |delta| delta.deinit(allocator);
        allocator.free(self.deltas);
    }
};

pub const Ref = struct {
    key: Key,
    digest: Digest,
    byte_len: u64,

    pub fn verifyBytes(self: *const Ref, bytes: []const u8) !void {
        if (self.byte_len != bytes.len) return error.Corrupt;
        try verify(bytes, self.digest);
    }
};

pub const Delta = struct {
    const Tag = enum(u8) { external = 0, inline_data = 1 };

    seq_start: u64,
    seq_end: u64,
    payload: union(Tag) {
        external: Ref,
        inline_data: []const u8,
    },

    pub fn deinit(self: Delta, allocator: Allocator) void {
        if (self.payload == .inline_data) allocator.free(self.payload.inline_data);
    }
};

pub const Entry = struct {
    block_id: u64,
    data: ?Block,
};

pub const Op = enum(u8) { write = 1, discard = 2 };

pub fn encodedDeltaSize(entries: []const Entry) usize {
    var total: usize = 6 + 5 * 8 + 4;
    for (entries) |*entry| {
        total += 17;
        if (entry.data != null) total += @sizeOf(Block);
    }
    return total;
}

pub fn encodeDelta(allocator: Allocator, head: *const Head, entries: []const Entry) ![]u8 {
    std.debug.assert(entries.len > 0);
    std.debug.assert(head.commit_seq >= entries.len);

    var frame = Frame{ .allocator = allocator };
    defer frame.deinit();

    try frame.bytes.ensureTotalCapacityPrecise(allocator, encodedDeltaSize(entries));

    const start = head.commit_seq - entries.len + 1;
    try frame.start("MFRD");
    try frame.int(u64, head.volume_id);
    try frame.int(u64, head.commit_epoch);
    try frame.int(u64, start);
    try frame.int(u64, head.commit_seq);
    try frame.int(u64, entries.len);

    for (entries, start..) |*entry, seq| {
        const op: Op = if (entry.data != null) .write else .discard;
        try frame.int(u8, @backingInt(op));
        try frame.int(u64, entry.block_id);
        try frame.int(u64, seq);
        if (entry.data) |*block| try frame.add(block);
    }
    return frame.finish();
}

fn readEpoch(reader: *Cursor, head: *const Head, previous: u64) !u64 {
    if (try reader.int(u64) != head.volume_id) return error.Corrupt;

    const epoch = try reader.int(u64);
    if (epoch == 0 or epoch < previous or epoch > head.commit_epoch) return error.Corrupt;
    return epoch;
}

pub fn applyDelta(
    data: []const u8,
    head: *const Head,
    delta: *const Delta,
    previous_epoch: u64,
    tree: ?*BlockTree,
) !u64 {
    if (delta.payload == .external) try delta.payload.external.verifyBytes(data);
    if (tree) |target| {
        if (target.block_count != head.block_count) return error.Corrupt;
    }

    var reader = try Cursor.init(data, "MFRD");
    const epoch = try readEpoch(&reader, head, previous_epoch);
    if (try reader.int(u64) != delta.seq_start) return error.Corrupt;
    if (try reader.int(u64) != delta.seq_end) return error.Corrupt;
    if (delta.seq_end == head.commit_seq and epoch != head.commit_epoch) return error.Corrupt;

    const count = try reader.int(u64);
    if (count != delta.seq_end - delta.seq_start + 1) return error.Corrupt;

    for (0..count) |index| {
        const op = try reader.int(u8);
        const block_id = try reader.int(u64);
        const seq = try reader.int(u64);
        if (block_id >= head.block_count or seq != delta.seq_start + index) return error.Corrupt;

        switch (op) {
            @backingInt(Op.write) => {
                const block = try reader.take(@sizeOf(Block));
                if (tree) |target| try target.set(block_id, block);
            },
            @backingInt(Op.discard) => if (tree) |target| target.clear(block_id),
            else => return error.Corrupt,
        }
    }

    try reader.finish();
    return epoch;
}

pub fn encodeBase(allocator: Allocator, head: *const Head, tree: *const BlockTree) ![]u8 {
    var frame = Frame{ .allocator = allocator };
    defer frame.deinit();

    const ids = try tree.sortedLiveIds(allocator);
    defer allocator.free(ids);

    const total_bytes = 50 + ids.len * (8 + @sizeOf(Block));
    try frame.bytes.ensureTotalCapacityPrecise(allocator, total_bytes);

    try frame.start("MFRB");
    try frame.int(u64, head.volume_id);
    try frame.int(u64, head.write_epoch);
    try frame.int(u64, head.commit_seq);
    try frame.int(u64, tree.block_count);
    try frame.int(u64, ids.len);

    for (ids) |id| {
        try frame.int(u64, id);
        const block = try frame.bytes.addManyAsArray(allocator, @sizeOf(Block));
        try tree.readNoPromote(id, block);
    }

    return frame.finish();
}

pub fn applyBase(data: []const u8, head: *const Head, tree: *BlockTree) !u64 {
    const base = head.base_ref orelse return error.Corrupt;
    try base.verifyBytes(data);

    var reader = try Cursor.init(data, "MFRB");
    const epoch = try readEpoch(&reader, head, 0);
    if (try reader.int(u64) != head.baseSeq()) return error.Corrupt;
    if (try reader.int(u64) != head.block_count) return error.Corrupt;
    if (tree.block_count != head.block_count) return error.Corrupt;

    const count = try reader.int(u64);
    const entry_bytes = 8 + @sizeOf(Block);
    if (count > tree.block_count or count != reader.rest.len / entry_bytes) return error.Corrupt;

    try tree.reserveLive(count);

    var next: u64 = 0;
    for (0..count) |_| {
        const block_id = try reader.int(u64);
        if (block_id < next or block_id >= tree.block_count) return error.Corrupt;

        const block = try reader.take(@sizeOf(Block));
        if (std.mem.allEqual(u8, block, 0)) return error.Corrupt;

        try tree.set(block_id, block);
        next = block_id + 1;
    }

    try reader.finish();
    return epoch;
}
