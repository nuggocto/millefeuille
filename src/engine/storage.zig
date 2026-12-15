const std = @import("std");
const Storage = @This();

pub const File = i32;

pub fn numberedName(prefix: *const [3]u8, id: u64) [23:0]u8 {
    var name: [23:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(&name, "{s}-{x:0>16}.mf", .{ prefix, id }) catch unreachable;
    return name;
}

pub fn parseNumberedName(prefix: *const [3]u8, name: []const u8) ?u64 {
    if (name.len != 23) return null;
    const id = std.fmt.parseInt(u64, name[4..20], 16) catch return null;
    if (id == 0 or !std.mem.eql(u8, name, &numberedName(prefix, id))) return null;
    return id;
}

pub const Stat = struct {
    kind: enum { regular, directory, block_device, char_device, other },
    size: u64,
};

pub const Name = struct {
    bytes: [256]u8 = @splat(0),
    len: u8,

    pub fn init(path: []const u8) !Name {
        try validate(path);

        var name: Name = .{ .len = @intCast(path.len) };
        @memcpy(name.bytes[0..path.len], path);
        return name;
    }

    pub fn slice(self: *const Name) [:0]const u8 {
        return self.bytes[0..self.len :0];
    }
};

backend: union(enum) {
    posix: *@import("storage_posix.zig"),
    sim: *@import("storage_sim.zig"),
},

fn validate(path: []const u8) !void {
    if (path.len == 0 or path.len > 255 or
        std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "..") or
        std.mem.findScalar(u8, path, '/') != null or
        std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
}

pub fn statPath(self: Storage, path: [:0]const u8) !Stat {
    try validate(path);

    switch (self.backend) {
        inline else => |backend| return backend.statPath(path),
    }
}

pub fn openFile(self: Storage, path: [:0]const u8) !File {
    try validate(path);

    switch (self.backend) {
        inline else => |backend| return backend.openFile(path),
    }
}

pub fn createFile(self: Storage, path: [:0]const u8) !File {
    try validate(path);

    switch (self.backend) {
        inline else => |backend| return backend.createFile(path),
    }
}

pub fn pread(self: Storage, file: File, buffer: []u8, offset: u64) !usize {
    if (offset > std.math.maxInt(i64)) return error.FileTooBig;

    switch (self.backend) {
        inline else => |backend| return backend.pread(file, buffer, offset),
    }
}

pub fn pwrite(self: Storage, file: File, bytes: []const u8, offset: u64) !usize {
    if (offset > std.math.maxInt(i64) -| bytes.len) return error.FileTooBig;

    switch (self.backend) {
        inline else => |backend| return backend.pwrite(file, bytes, offset),
    }
}

pub fn fsyncFile(self: Storage, file: File) !void {
    switch (self.backend) {
        inline else => |backend| return backend.fsyncFile(file),
    }
}

pub fn readExact(self: Storage, file: File, buffer: []u8, offset: u64) !void {
    var done: usize = 0;
    while (done < buffer.len) {
        const n = try self.pread(file, buffer[done..], offset + done);
        if (n == 0) return error.Truncated;
        done += n;
    }
}

pub fn writeAll(self: Storage, file: File, bytes: []const u8, offset: u64) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = try self.pwrite(file, bytes[done..], offset + done);
        if (n == 0) return error.InputOutput;
        done += n;
    }
}

pub fn requireSync(outcome: anytype) !void {
    outcome catch |err| switch (err) {
        error.PowerLoss => return error.PowerLoss,
        else => return error.RecoveryRequired,
    };
}

pub fn ftruncate(self: Storage, file: File, size: u64) !void {
    if (size > std.math.maxInt(i64)) return error.FileTooBig;

    switch (self.backend) {
        inline else => |backend| return backend.ftruncate(file, size),
    }
}

pub fn fileSize(self: Storage, file: File) !u64 {
    switch (self.backend) {
        inline else => |backend| return backend.fileSize(file),
    }
}

pub fn closeFile(self: Storage, file: File) !void {
    switch (self.backend) {
        inline else => |backend| return backend.closeFile(file),
    }
}

pub fn rename(self: Storage, from: [:0]const u8, to: [:0]const u8) !void {
    try validate(from);
    try validate(to);

    switch (self.backend) {
        inline else => |backend| return backend.rename(from, to),
    }
}

pub fn unlink(self: Storage, path: [:0]const u8) !void {
    try validate(path);

    switch (self.backend) {
        inline else => |backend| return backend.unlink(path),
    }
}

pub fn listDir(self: Storage, allocator: std.mem.Allocator) ![]Name {
    switch (self.backend) {
        inline else => |backend| return backend.listDir(allocator),
    }
}

pub fn fsyncDir(self: Storage) !void {
    switch (self.backend) {
        inline else => |backend| return backend.fsyncDir(),
    }
}

pub fn lockExclusive(self: Storage, file: File) !void {
    switch (self.backend) {
        inline else => |backend| return backend.lockExclusive(file),
    }
}

pub fn unlock(self: Storage, file: File) !void {
    switch (self.backend) {
        inline else => |backend| return backend.unlock(file),
    }
}

fn testFileOperations(storage: Storage) !void {
    const testing = std.testing;

    try testing.expectError(error.InvalidPath, storage.createFile("../escape"));
    try testing.expectError(error.InvalidPath, storage.openFile("name\x00extra"));
    try testing.expectError(error.FileNotFound, storage.openFile("a"));

    const first = try storage.createFile("a");
    defer storage.closeFile(first) catch |err| std.debug.panic("close failed with {t}", .{err});
    try testing.expectError(error.PathAlreadyExists, storage.createFile("a"));

    try testing.expectEqual(3, try storage.pwrite(first, "abc", 2));
    try testing.expectEqual(5, try storage.fileSize(first));
    try storage.fsyncFile(first);
    try storage.rename("a", "b");
    try storage.fsyncDir();

    try testing.expectError(error.FileNotFound, storage.statPath("a"));
    try testing.expectEqual(Stat{ .kind = .regular, .size = 5 }, try storage.statPath("b"));
    const names = try storage.listDir(testing.allocator);
    defer testing.allocator.free(names);
    try testing.expectEqual(1, names.len);
    try testing.expectEqualStrings("b", names[0].slice());

    const second = try storage.openFile("b");
    defer storage.closeFile(second) catch |err| std.debug.panic("close failed with {t}", .{err});
    try storage.lockExclusive(first);
    try testing.expectError(error.WouldBlock, storage.lockExclusive(second));
    try storage.unlock(first);
    try storage.lockExclusive(second);

    try storage.ftruncate(first, 4);
    try storage.ftruncate(first, 5);
    try storage.unlink("b");
    try testing.expectError(error.FileNotFound, storage.openFile("b"));

    var bytes: [8]u8 = undefined;
    try testing.expectEqual(5, try storage.pread(second, &bytes, 0));
    try testing.expectEqualStrings("\x00\x00ab\x00", bytes[0..5]);
    try testing.expectEqual(0, try storage.pread(first, &bytes, 5));
}

test "Linux positional I/O and directory operations" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var posix: @import("storage_posix.zig") = .{ .dir = tmp.dir };
    try testFileOperations(posix.storage());
}

test "simulated positional I/O and directory operations" {
    var sim = @import("storage_sim.zig").init(std.testing.allocator, 1);
    defer sim.deinit();

    try testFileOperations(sim.storage());
}
