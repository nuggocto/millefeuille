const std = @import("std");
const linux = std.os.linux;
const Storage = @import("storage.zig");
const File = Storage.File;
const PosixStorage = @This();

pub const Event = union(enum) {
    created: [:0]const u8,
    before_unlink: [:0]const u8,
    unlinked: [:0]const u8,
    written_through: u64,
    before_sync,
    after_sync,
};

dir: std.Io.Dir,
observe: ?*const fn (*PosixStorage, File, Event) error{InputOutput}!void = null,

fn retry(comptime call: anytype, args: anytype) !usize {
    while (true) {
        const rc = @call(.auto, call, args);
        if (linux.errno(rc) == .INTR) continue;
        return result(rc);
    }
}

fn openDirectory(parent: File, name: [:0]const u8) !File {
    const fd = retry(linux.openat, .{ parent, name, linux.O{
        .NOFOLLOW = true,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, @as(linux.mode_t, 0) }) catch |err| switch (err) {
        error.InvalidPath => return error.UnsafePath,
        else => return err,
    };

    return @intCast(fd);
}

pub fn openLabDir(path: [:0]const u8) !std.Io.Dir {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.UnsafePath;

    var fd = try openDirectory(linux.AT.FDCWD, if (path[0] == '/') "/" else ".");
    errdefer _ = linux.close(fd);

    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const name = Storage.Name.init(part) catch return error.UnsafePath;
        const next = try openDirectory(fd, name.slice());
        _ = linux.close(fd);
        fd = next;
    }

    if ((try fstat(fd)).kind != .directory) return error.UnsafePath;
    return .{ .handle = fd };
}

pub fn storage(self: *PosixStorage) Storage {
    return .{ .backend = .{ .posix = self } };
}

fn result(rc: usize) !usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .BADF => error.InvalidHandle,
        .AGAIN => error.WouldBlock,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .ACCES, .PERM, .ROFS => error.AccessDenied,
        .LOOP, .ISDIR, .NOTDIR => error.InvalidPath,
        .INTR => error.Interrupted,
        else => error.InputOutput,
    };
}

const LinuxStat = extern struct {
    dev: u64,
    ino: u64,
    nlink: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    pad: u32,
    rdev: u64,
    size: i64,
    blksize: i64,
    blocks: i64,
    times: [6]u64,
    unused: [3]i64,
};

comptime {
    if (@sizeOf(LinuxStat) != 144 or @offsetOf(LinuxStat, "mode") != 24 or
        @offsetOf(LinuxStat, "size") != 48) @compileError("Unexpected Linux x86_64 stat layout");
}

fn fstat(file: File) !Storage.Stat {
    var stat: LinuxStat = undefined;
    _ = try retry(linux.syscall2, .{ .fstat, @as(usize, @bitCast(@as(isize, file))), @intFromPtr(&stat) });

    return .{
        .kind = switch (stat.mode & linux.S.IFMT) {
            linux.S.IFREG => .regular,
            linux.S.IFDIR => .directory,
            linux.S.IFCHR => .char_device,
            linux.S.IFBLK => .block_device,
            else => .other,
        },
        .size = std.math.cast(u64, stat.size) orelse return error.FileTooBig,
    };
}

pub fn statPath(self: *PosixStorage, path: [:0]const u8) !Storage.Stat {
    const fd: File = @intCast(try retry(linux.openat, .{ self.dir.handle, path, linux.O{
        .PATH = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, @as(linux.mode_t, 0) }));
    defer _ = linux.close(fd);

    return fstat(fd);
}

pub fn openFile(self: *PosixStorage, path: [:0]const u8) !File {
    if ((try self.statPath(path)).kind != .regular) return error.InvalidPath;

    const fd: File = @intCast(try retry(linux.openat, .{ self.dir.handle, path, linux.O{
        .ACCMODE = .RDWR,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, @as(linux.mode_t, 0) }));
    errdefer _ = linux.close(fd);
    if ((try fstat(fd)).kind != .regular) return error.InvalidPath;
    return fd;
}

pub fn createFile(self: *PosixStorage, path: [:0]const u8) !File {
    const file: File = @intCast(try retry(linux.openat, .{ self.dir.handle, path, linux.O{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, @as(linux.mode_t, 0o600) }));
    errdefer _ = linux.close(file);
    if (self.observe) |observe| try observe(self, file, .{ .created = path });
    return file;
}

pub fn pread(_: *PosixStorage, file: File, buffer: []u8, offset: u64) !usize {
    return retry(linux.pread, .{ file, buffer.ptr, buffer.len, @as(i64, @intCast(offset)) });
}

pub fn pwrite(self: *PosixStorage, file: File, bytes: []const u8, offset: u64) !usize {
    const n = try retry(linux.pwrite, .{ file, bytes.ptr, bytes.len, @as(i64, @intCast(offset)) });
    if (self.observe) |observe| try observe(self, file, .{ .written_through = offset + n });
    return n;
}

pub fn fsyncFile(self: *PosixStorage, file: File) !void {
    if (self.observe) |observe| try observe(self, file, .before_sync);
    _ = try retry(linux.fsync, .{file});
    if (self.observe) |observe| try observe(self, file, .after_sync);
}

pub fn ftruncate(_: *PosixStorage, file: File, size: u64) !void {
    _ = try retry(linux.ftruncate, .{ file, @as(i64, @intCast(size)) });
}

pub fn fileSize(_: *PosixStorage, file: File) !u64 {
    return (try fstat(file)).size;
}

pub fn closeFile(_: *PosixStorage, file: File) !void {
    const rc = linux.close(file);
    if (linux.errno(rc) == .INTR) return;
    _ = try result(rc);
}

pub fn rename(self: *PosixStorage, from: [:0]const u8, to: [:0]const u8) !void {
    _ = try retry(linux.renameat, .{ self.dir.handle, from, self.dir.handle, to });
}

pub fn unlink(self: *PosixStorage, path: [:0]const u8) !void {
    if (self.observe) |observe| try observe(self, self.dir.handle, .{ .before_unlink = path });
    _ = try retry(linux.unlinkat, .{ self.dir.handle, path, @as(u32, 0) });
    if (self.observe) |observe| try observe(self, self.dir.handle, .{ .unlinked = path });
}

pub fn listDir(self: *PosixStorage, allocator: std.mem.Allocator) ![]Storage.Name {
    const fd: File = @intCast(try retry(linux.openat, .{ self.dir.handle, ".", linux.O{
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, @as(linux.mode_t, 0) }));
    defer _ = linux.close(fd);

    var names: std.ArrayList(Storage.Name) = .empty;
    errdefer names.deinit(allocator);

    var buffer: [4096]u8 = undefined;
    while (true) {
        const len = try retry(linux.getdents64, .{ fd, &buffer, buffer.len });
        if (len == 0) break;

        var offset: usize = 0;
        while (offset < len) {
            const record = buffer[offset..len];
            const name_start = @offsetOf(linux.dirent64, "name");
            const size_at = @offsetOf(linux.dirent64, "reclen");
            if (record.len <= name_start) return error.InputOutput;

            const size = std.mem.readInt(u16, record[size_at..][0..2], .little);
            if (size <= name_start or size > record.len) return error.InputOutput;
            offset += size;

            const name = std.mem.sliceTo(record[name_start..size], 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            try names.append(allocator, try Storage.Name.init(name));
        }
    }

    return names.toOwnedSlice(allocator);
}

pub fn fsyncDir(self: *PosixStorage) !void {
    _ = try retry(linux.fsync, .{self.dir.handle});
}

pub fn lockExclusive(_: *PosixStorage, file: File) !void {
    _ = try retry(linux.flock, .{ file, @as(i32, std.posix.LOCK.EX | std.posix.LOCK.NB) });
}
