const std = @import("std");
const Storage = @import("../engine/storage.zig");
const Allocator = std.mem.Allocator;
const ObjectStore = @This();

pub const VTable = struct {
    put: *const fn (*anyopaque, []const u8, []const u8) anyerror!void,
    get: *const fn (*anyopaque, Allocator, []const u8) anyerror![]u8,
    exists: *const fn (*anyopaque, []const u8) anyerror!bool,
    delete: *const fn (*anyopaque, []const u8) anyerror!void,
};

context: *anyopaque,
vtable: *const VTable,

pub fn put(self: ObjectStore, key: []const u8, data: []const u8) !void {
    return self.vtable.put(self.context, key, data);
}

pub fn get(self: ObjectStore, allocator: Allocator, key: []const u8) ![]u8 {
    return self.vtable.get(self.context, allocator, key);
}

pub fn exists(self: ObjectStore, key: []const u8) !bool {
    return self.vtable.exists(self.context, key);
}

pub fn delete(self: ObjectStore, key: []const u8) !void {
    return self.vtable.delete(self.context, key);
}

pub fn validateKey(key: []const u8) !void {
    if (key.len == 0 or key.len > 255 or key[0] == '.' or std.mem.find(u8, key, "..") != null or
        std.mem.eql(u8, key, LocalObjectStore.marker) or std.mem.eql(u8, key, LocalObjectStore.staging)) return error.InvalidKey;
    for (key) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidKey;
    }
}

pub const LocalObjectStore = struct {
    const marker = "objects.mf";
    const magic = "MILLEOBJ\x01";
    const staging = "object.tmp";

    storage: Storage,
    lock: ?Storage.File,
    failed: bool = false,

    pub fn init(allocator: Allocator, storage: Storage) !LocalObjectStore {
        const names = try storage.listDir(allocator);
        defer allocator.free(names);
        if (names.len != 0) return error.DirectoryNotEmpty;

        const file = try storage.createFile(marker);
        errdefer storage.closeFile(file) catch {};
        try storage.lockExclusive(file);
        try storage.writeAll(file, magic, 0);
        try Storage.requireSync(storage.fsyncFile(file));
        try Storage.requireSync(storage.fsyncDir());
        return .{ .storage = storage, .lock = file };
    }

    pub fn open(storage: Storage) !LocalObjectStore {
        const file = try storage.openFile(marker);
        errdefer storage.closeFile(file) catch {};
        try storage.lockExclusive(file);

        var header: [magic.len]u8 = undefined;
        if (try storage.fileSize(file) != header.len) return error.InvalidObjectStore;
        try storage.readExact(file, &header, 0);
        if (!std.mem.eql(u8, &header, magic)) return error.InvalidObjectStore;

        if (try present(storage, staging)) try storage.unlink(staging);
        try Storage.requireSync(storage.fsyncDir());
        return .{ .storage = storage, .lock = file };
    }

    pub fn close(self: *LocalObjectStore) !void {
        const file = self.lock orelse return;
        self.lock = null;
        try self.storage.closeFile(file);
    }

    pub fn store(self: *LocalObjectStore) ObjectStore {
        return .{
            .context = self,
            .vtable = &.{ .put = writeObject, .get = readObject, .exists = hasObject, .delete = removeObject },
        };
    }

    fn from(ctx: *anyopaque) !*LocalObjectStore {
        const self: *LocalObjectStore = @ptrCast(@alignCast(ctx));
        if (self.lock == null or self.failed) return error.RecoveryRequired;
        return self;
    }

    fn name(key: []const u8) !Storage.Name {
        try validateKey(key);
        return Storage.Name.init(key);
    }

    fn present(storage: Storage, path: [:0]const u8) !bool {
        const stat = storage.statPath(path) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        if (stat.kind != .regular) return error.UnsafePath;
        return true;
    }

    fn hasObject(ctx: *anyopaque, key: []const u8) !bool {
        const self = try from(ctx);
        const path = try name(key);
        return present(self.storage, path.slice());
    }

    fn writeObject(ctx: *anyopaque, key: []const u8, data: []const u8) !void {
        const self = try from(ctx);
        const path = try name(key);
        const storage = self.storage;
        if (try present(storage, path.slice())) return error.ObjectAlreadyExists;

        errdefer self.failed = true;
        const file = try storage.createFile(staging);
        {
            errdefer storage.closeFile(file) catch {};
            try storage.writeAll(file, data, 0);
            try Storage.requireSync(storage.fsyncFile(file));
        }
        try storage.closeFile(file);
        try storage.rename(staging, path.slice());
        try Storage.requireSync(storage.fsyncDir());
    }

    fn readObject(ctx: *anyopaque, allocator: Allocator, key: []const u8) ![]u8 {
        const self = try from(ctx);
        const path = try name(key);
        const storage = self.storage;
        const file = storage.openFile(path.slice()) catch |err| switch (err) {
            error.FileNotFound => return error.ObjectNotFound,
            else => return err,
        };

        const data = blk: {
            errdefer storage.closeFile(file) catch {};
            const bytes = try allocator.alloc(u8, try storage.fileSize(file));
            errdefer allocator.free(bytes);
            try storage.readExact(file, bytes, 0);
            break :blk bytes;
        };
        errdefer allocator.free(data);
        try storage.closeFile(file);
        return data;
    }

    fn removeObject(ctx: *anyopaque, key: []const u8) !void {
        const self = try from(ctx);
        const path = try name(key);
        if (!try present(self.storage, path.slice())) return;

        errdefer self.failed = true;
        try self.storage.unlink(path.slice());
        try Storage.requireSync(self.storage.fsyncDir());
    }
};

test "local objects require safe keys, exclusive ownership and immutable writes" {
    const testing = std.testing;
    var disk = @import("../engine/storage_sim.zig").init(testing.allocator, 17);
    defer disk.deinit();
    var local = try LocalObjectStore.init(testing.allocator, disk.storage());
    defer local.close() catch @panic("close failed");
    const objects = local.store();
    try testing.expectError(error.WouldBlock, LocalObjectStore.open(disk.storage()));

    for ([_][]const u8{ "", ".", "..", "a..b", "/abs", "a/b", "nul\x00", "objects.mf", "object.tmp" }) |bad| {
        try testing.expectError(error.InvalidKey, objects.put(bad, "x"));
        try testing.expectError(error.InvalidKey, objects.get(testing.allocator, bad));
        try testing.expectError(error.InvalidKey, objects.exists(bad));
        try testing.expectError(error.InvalidKey, objects.delete(bad));
    }

    try objects.put("one", "first");
    try testing.expectError(error.ObjectAlreadyExists, objects.put("one", "second"));
    try local.close();
    local = try LocalObjectStore.open(disk.storage());
    const data = try objects.get(testing.allocator, "one");
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("first", data);
    try objects.delete("one");
    try objects.delete("one");
    try testing.expectError(error.ObjectNotFound, objects.get(testing.allocator, "one"));
}

test "local store only removes abandoned staging files under a valid marker and recovers after failed sync" {
    const testing = std.testing;
    var disk = @import("../engine/storage_sim.zig").init(testing.allocator, 31);
    defer disk.deinit();
    const storage = disk.storage();
    const file = try storage.createFile("object.tmp");
    try storage.closeFile(file);
    try testing.expectError(error.FileNotFound, LocalObjectStore.open(storage));
    try testing.expectError(error.DirectoryNotEmpty, LocalObjectStore.init(testing.allocator, storage));
    try storage.unlink("object.tmp");

    var local = try LocalObjectStore.init(testing.allocator, storage);
    defer local.close() catch @panic("close failed");
    const objects = local.store();
    try objects.put("old", "durable");
    disk.fail_sync_at = disk.step + 4;
    try testing.expectError(error.RecoveryRequired, objects.put("new", "incomplete"));
    try testing.expectError(error.RecoveryRequired, objects.exists("new"));
    try local.close();

    local = try LocalObjectStore.open(storage);
    try testing.expectError(error.FileNotFound, storage.statPath("object.tmp"));
    try testing.expect(!try objects.exists("new"));
    try testing.expect(try objects.exists("old"));
    try objects.put("new", "complete");
}
