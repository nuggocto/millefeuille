const std = @import("std");
const testing = std.testing;
const Storage = @import("storage.zig");
const File = Storage.File;
const Name = Storage.Name;
const SimStorage = @This();

const Bytes = std.ArrayList(u8);
const sector_size = 512;

const Inode = struct {
    name: ?Name,
    durable_name: ?Name = null,
    cache: Bytes = .empty,
    disk: Bytes = .empty,
    dirty: std.ArrayList(bool) = .empty,

    opens: usize = 0,
    lock: ?File = null,

    fn destroy(self: *Inode, allocator: std.mem.Allocator) void {
        self.cache.deinit(allocator);
        self.disk.deinit(allocator);
        self.dirty.deinit(allocator);
        allocator.destroy(self);
    }

    fn persist(self: *Inode, start: usize, end: usize) void {
        if (start >= end) return;

        if (self.disk.items.len < end) {
            const previous = self.disk.items.len;
            self.disk.items.len = end;
            @memset(self.disk.items[previous..end], 0);
        }

        @memcpy(self.disk.items[start..end], self.cache.items[start..end]);
    }

    fn writeBack(self: *Inode, random: ?std.Random) void {
        for (self.dirty.items, 0..) |dirty, sector| {
            if (!dirty) continue;
            if (random) |rng| {
                if (!rng.boolean()) continue;
            }

            const offset = sector * sector_size;
            self.persist(offset, @min(offset + sector_size, self.cache.items.len));
        }

        if (random == null) self.disk.shrinkRetainingCapacity(self.cache.items.len);
        @memset(self.dirty.items, false);
    }

    fn dropCache(self: *Inode) void {
        self.cache.clearRetainingCapacity();
        self.cache.appendSliceAssumeCapacity(self.disk.items);
        @memset(self.dirty.items, false);
    }
};

allocator: std.mem.Allocator,
prng: std.Random.DefaultPrng,
inodes: std.ArrayList(*Inode) = .empty,
handles: std.ArrayList(?*Inode) = .empty,

step: u64 = 0,
crash_at: ?u64 = null,
reorder_on_crash: bool = false,
tear_at: ?u64 = null,
tear_after_bytes: ?usize = null,
fail_sync_at: ?u64 = null,
byte_limit: ?usize = null,

pub fn init(allocator: std.mem.Allocator, seed: u64) SimStorage {
    return .{ .allocator = allocator, .prng = .init(seed) };
}

pub fn deinit(self: *SimStorage) void {
    for (self.inodes.items) |inode| inode.destroy(self.allocator);
    self.inodes.deinit(self.allocator);
    self.handles.deinit(self.allocator);
}

pub fn storage(self: *SimStorage) Storage {
    return .{ .backend = .{ .sim = self } };
}

fn begin(self: *SimStorage) !void {
    self.step += 1;
    if (self.crash_at == self.step) {
        self.crash();
        return error.PowerLoss;
    }
}

fn collect(self: *SimStorage) void {
    var i: usize = 0;
    while (i < self.inodes.items.len) {
        const inode = self.inodes.items[i];
        if (inode.opens == 0 and inode.name == null and inode.durable_name == null) {
            _ = self.inodes.swapRemove(i);
            inode.destroy(self.allocator);
        } else {
            i += 1;
        }
    }
}

pub fn crash(self: *SimStorage) void {
    self.handles.clearRetainingCapacity();
    for (self.inodes.items) |inode| {
        if (self.reorder_on_crash) inode.writeBack(self.prng.random());

        inode.dropCache();
        inode.name = inode.durable_name;
        inode.opens = 0;
        inode.lock = null;
    }

    self.collect();
}

pub fn corrupt(self: *SimStorage, path: []const u8, offset: u64, xor_mask: u8) !void {
    for (self.inodes.items) |inode| {
        const name = inode.durable_name orelse continue;
        if (!std.mem.eql(u8, name.slice(), path)) continue;
        if (offset >= inode.disk.items.len) return error.OutOfBounds;

        inode.disk.items[offset] ^= xor_mask;
        return;
    }

    return error.FileNotFound;
}

fn lookup(self: *SimStorage, path: []const u8) ?*Inode {
    for (self.inodes.items) |inode| {
        const name = inode.name orelse continue;
        if (std.mem.eql(u8, name.slice(), path)) return inode;
    }

    return null;
}

fn get(self: *SimStorage, file: File) !*Inode {
    if (file < 0 or file >= self.handles.items.len) return error.InvalidHandle;

    return self.handles.items[@intCast(file)] orelse error.InvalidHandle;
}

fn attach(self: *SimStorage, inode: *Inode) !File {
    for (self.handles.items, 0..) |*entry, index| {
        if (entry.* != null) continue;

        entry.* = inode;
        inode.opens += 1;
        return @intCast(index);
    }

    const index = std.math.cast(File, self.handles.items.len) orelse return error.TooManyFiles;
    try self.handles.append(self.allocator, inode);
    inode.opens += 1;
    return index;
}

pub fn statPath(self: *SimStorage, path: [:0]const u8) !Storage.Stat {
    try self.begin();
    const inode = self.lookup(path) orelse return error.FileNotFound;

    return .{ .kind = .regular, .size = inode.cache.items.len };
}

pub fn openFile(self: *SimStorage, path: [:0]const u8) !File {
    try self.begin();
    const inode = self.lookup(path) orelse return error.FileNotFound;

    return self.attach(inode);
}

pub fn createFile(self: *SimStorage, path: [:0]const u8) !File {
    try self.begin();
    if (self.lookup(path) != null) return error.PathAlreadyExists;

    const name = try Name.init(path);
    try self.inodes.ensureUnusedCapacity(self.allocator, 1);
    const inode = try self.allocator.create(Inode);
    errdefer self.allocator.destroy(inode);
    inode.* = .{ .name = name };

    const file = try self.attach(inode);
    self.inodes.appendAssumeCapacity(inode);
    return file;
}

pub fn pread(self: *SimStorage, file: File, buffer: []u8, offset: u64) !usize {
    try self.begin();
    const bytes = (try self.get(file)).cache.items;
    if (offset >= bytes.len) return 0;

    const len = @min(buffer.len, bytes.len - offset);
    @memcpy(buffer[0..len], bytes[offset..][0..len]);
    return len;
}

fn resize(self: *SimStorage, inode: *Inode, size: usize) !void {
    const old = inode.cache.items.len;
    if (size <= old) {
        inode.cache.shrinkRetainingCapacity(size);
        return;
    }

    if (self.byte_limit) |limit| {
        var available = limit;
        for (self.inodes.items) |other| available -|= other.cache.items.len;
        if (size - old > available) return error.NoSpaceLeft;
    }

    const sectors = (size + sector_size - 1) / sector_size;
    if (sectors > inode.dirty.items.len) {
        const previous = inode.dirty.items.len;
        try inode.dirty.resize(self.allocator, sectors);
        @memset(inode.dirty.items[previous..], false);
    }

    try inode.disk.ensureTotalCapacity(self.allocator, size);
    try inode.cache.resize(self.allocator, size);
    @memset(inode.cache.items[old..], 0);
    @memset(inode.dirty.items[old / sector_size .. sectors], true);
}

pub fn pwrite(self: *SimStorage, file: File, bytes: []const u8, offset: u64) !usize {
    try self.begin();
    const inode = try self.get(file);
    if (bytes.len == 0) return 0;

    const end = offset + bytes.len;
    if (end > inode.cache.items.len) try self.resize(inode, end);
    @memcpy(inode.cache.items[offset..end], bytes);
    @memset(inode.dirty.items[offset / sector_size .. (end - 1) / sector_size + 1], true);

    if (self.tear_at == self.step) {
        const cut = self.tear_after_bytes orelse self.prng.random().uintLessThan(usize, bytes.len);
        inode.persist(offset, offset + @min(cut, bytes.len));
        inode.dropCache();
        self.crash();
        return error.PowerLoss;
    }

    return bytes.len;
}

pub fn fsyncFile(self: *SimStorage, file: File) !void {
    try self.begin();
    const inode = try self.get(file);
    if (self.fail_sync_at == self.step) {
        inode.dropCache();
        return error.InputOutput;
    }

    inode.writeBack(null);
}

pub fn ftruncate(self: *SimStorage, file: File, size: u64) !void {
    try self.begin();
    try self.resize(try self.get(file), size);
}

pub fn fileSize(self: *SimStorage, file: File) !u64 {
    try self.begin();
    return (try self.get(file)).cache.items.len;
}

pub fn closeFile(self: *SimStorage, file: File) !void {
    try self.begin();
    const inode = try self.get(file);

    self.handles.items[@intCast(file)] = null;
    if (inode.lock == file) inode.lock = null;
    inode.opens -= 1;
    self.collect();
}

pub fn rename(self: *SimStorage, from: [:0]const u8, to: [:0]const u8) !void {
    try self.begin();
    const inode = self.lookup(from) orelse return error.FileNotFound;
    const name = try Name.init(to);

    if (self.lookup(to)) |old| old.name = null;
    inode.name = name;
    self.collect();
}

pub fn unlink(self: *SimStorage, path: [:0]const u8) !void {
    try self.begin();
    const inode = self.lookup(path) orelse return error.FileNotFound;

    inode.name = null;
    self.collect();
}

pub fn listDir(self: *SimStorage, allocator: std.mem.Allocator) ![]Name {
    try self.begin();
    var names: std.ArrayList(Name) = .empty;
    errdefer names.deinit(allocator);

    for (self.inodes.items) |inode| {
        if (inode.name) |name| try names.append(allocator, name);
    }

    return names.toOwnedSlice(allocator);
}

pub fn fsyncDir(self: *SimStorage) !void {
    try self.begin();
    if (self.fail_sync_at == self.step) {
        for (self.inodes.items) |inode| inode.name = inode.durable_name;
        self.collect();
        return error.InputOutput;
    }

    for (self.inodes.items) |inode| inode.durable_name = inode.name;
    self.collect();
}

pub fn lockExclusive(self: *SimStorage, file: File) !void {
    try self.begin();
    const inode = try self.get(file);
    if (inode.lock != null and inode.lock != file) return error.WouldBlock;

    inode.lock = file;
}

pub fn unlock(self: *SimStorage, file: File) !void {
    try self.begin();
    const inode = try self.get(file);
    if (inode.lock == file) inode.lock = null;
}

test "directory durability is independent of file contents across replacement and unlink" {
    var sim = init(testing.allocator, 8);
    defer sim.deinit();
    const io = sim.storage();

    const a = try io.createFile("a");
    _ = try io.pwrite(a, "old", 0);
    try io.fsyncFile(a);
    const b = try io.createFile("b");
    _ = try io.pwrite(b, "lost", 0);
    try io.fsyncDir();
    try io.rename("b", "a");
    sim.crash();

    const old = try io.openFile("a");
    const replacement = try io.openFile("b");
    try testing.expectEqual(0, try io.fileSize(replacement));
    _ = try io.pwrite(replacement, "new", 0);
    try io.fsyncFile(replacement);
    try io.rename("b", "a");
    try io.fsyncDir();

    var buffer: [3]u8 = undefined;
    try testing.expectEqual(3, try io.pread(old, &buffer, 0));
    try testing.expectEqualStrings("old", &buffer);
    try io.unlink("a");
    sim.crash();

    try testing.expectError(error.FileNotFound, io.openFile("b"));
    try testing.expectEqual(3, try io.pread(try io.openFile("a"), &buffer, 0));
    try testing.expectEqualStrings("new", &buffer);
    try io.unlink("a");
    try io.fsyncDir();
    sim.crash();
    try testing.expectError(error.FileNotFound, io.openFile("a"));
}

test "failed sync drops dirty bytes and ENOSPC limits growth across files" {
    var sim = init(testing.allocator, 3);
    defer sim.deinit();
    const io = sim.storage();
    sim.byte_limit = 5;

    const a = try io.createFile("a");
    const b = try io.createFile("b");
    try io.fsyncDir();
    try io.ftruncate(a, 3);
    try io.fsyncFile(a);
    _ = try io.pwrite(b, "ab", 0);
    try testing.expectError(error.NoSpaceLeft, io.pwrite(a, "x", 3));
    try testing.expectError(error.NoSpaceLeft, io.ftruncate(b, 3));

    _ = try io.pwrite(a, "abc", 0);
    sim.fail_sync_at = sim.step + 1;
    try testing.expectError(error.InputOutput, io.fsyncFile(a));
    try io.fsyncFile(a);
    sim.crash();

    var buffer: [3]u8 = undefined;
    try testing.expectEqual(3, try io.pread(try io.openFile("a"), &buffer, 0));
    try testing.expectEqualStrings("\x00\x00\x00", &buffer);
    try testing.expectEqual(0, (try io.statPath("b")).size);
}

fn replay(seed: u64, tear: bool) ![8192]u8 {
    var sim = init(testing.allocator, seed);
    defer sim.deinit();
    const io = sim.storage();

    const file = try io.createFile("data");
    try io.ftruncate(file, 8192);
    try io.fsyncFile(file);
    try io.fsyncDir();

    const bytes: [8192]u8 = @splat(1);
    if (tear) {
        sim.tear_at = sim.step + 1;
        try testing.expectError(error.PowerLoss, io.pwrite(file, &bytes, 0));
    } else {
        sim.reorder_on_crash = true;
        _ = try io.pwrite(file, &bytes, 0);
        sim.crash();
    }

    var buffer: [8192]u8 = undefined;
    try testing.expectEqual(buffer.len, try io.pread(try io.openFile("data"), &buffer, 0));
    return buffer;
}

test "seeded sector reordering and torn writes replay byte for byte" {
    const sectors = try replay(91, false);
    try testing.expectEqualSlices(u8, &sectors, &try replay(91, false));

    var saw_gap = false;
    var saw_reordering = false;
    for (0..16) |i| {
        const sector = sectors[i * 512 ..][0..512];
        try testing.expect(std.mem.allEqual(u8, sector, sector[0]));
        if (sector[0] == 0) saw_gap = true;
        if (saw_gap and sector[0] == 1) saw_reordering = true;
    }
    try testing.expect(saw_reordering);

    const torn = try replay(91, true);
    try testing.expectEqualSlices(u8, &torn, &try replay(91, true));
    const cut = std.mem.findScalar(u8, &torn, 0) orelse return error.ExpectedTornWrite;
    try testing.expect(cut > 0);
    try testing.expect(std.mem.allEqual(u8, torn[cut..], 0));
}

test "sync and crash writeback leave corruption in a clean sector intact" {
    var sim = init(testing.allocator, 91);
    defer sim.deinit();
    const io = sim.storage();
    const file = try io.createFile("data");
    try io.ftruncate(file, 1024);
    try io.fsyncFile(file);
    try io.fsyncDir();

    try sim.corrupt("data", 0, 0x80);
    _ = try io.pwrite(file, "x", 512);
    try io.fsyncFile(file);
    sim.reorder_on_crash = true;
    sim.crash();

    var bytes: [1024]u8 = undefined;
    try testing.expectEqual(1024, try io.pread(try io.openFile("data"), &bytes, 0));
    try testing.expectEqual(0x80, bytes[0]);
    try testing.expectEqual('x', bytes[512]);
}
