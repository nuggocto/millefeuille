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

fn openDirectory(parent: File, name: [:0]const u8) !File {
    const fd = result(linux.openat(parent, name, .{
        .NOFOLLOW = true,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0)) catch |err| switch (err) {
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
    _ = try result(linux.syscall2(.fstat, @bitCast(@as(isize, file)), @intFromPtr(&stat)));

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
    const fd: File = @intCast(try result(linux.openat(self.dir.handle, path, .{
        .PATH = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0)));
    defer _ = linux.close(fd);

    return fstat(fd);
}

pub fn openFile(self: *PosixStorage, path: [:0]const u8) !File {
    if ((try self.statPath(path)).kind != .regular) return error.InvalidPath;

    return @intCast(try result(linux.openat(self.dir.handle, path, .{
        .ACCMODE = .RDWR,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0)));
}

pub fn createFile(self: *PosixStorage, path: [:0]const u8) !File {
    const file: File = @intCast(try result(linux.openat(self.dir.handle, path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o600)));
    errdefer _ = linux.close(file);
    if (self.observe) |observe| try observe(self, file, .{ .created = path });
    return file;
}

pub fn pread(_: *PosixStorage, file: File, buffer: []u8, offset: u64) !usize {
    return result(linux.pread(file, buffer.ptr, buffer.len, @intCast(offset)));
}

pub fn pwrite(self: *PosixStorage, file: File, bytes: []const u8, offset: u64) !usize {
    const n = try result(linux.pwrite(file, bytes.ptr, bytes.len, @intCast(offset)));
    if (self.observe) |observe| try observe(self, file, .{ .written_through = offset + n });
    return n;
}

pub fn fsyncFile(self: *PosixStorage, file: File) !void {
    if (self.observe) |observe| try observe(self, file, .before_sync);
    _ = try result(linux.fsync(file));
    if (self.observe) |observe| try observe(self, file, .after_sync);
}

pub fn ftruncate(_: *PosixStorage, file: File, size: u64) !void {
    _ = try result(linux.ftruncate(file, @intCast(size)));
}

pub fn fileSize(_: *PosixStorage, file: File) !u64 {
    return (try fstat(file)).size;
}

pub fn closeFile(_: *PosixStorage, file: File) !void {
    _ = try result(linux.close(file));
}

pub fn rename(self: *PosixStorage, from: [:0]const u8, to: [:0]const u8) !void {
    _ = try result(linux.renameat(self.dir.handle, from, self.dir.handle, to));
}

pub fn unlink(self: *PosixStorage, path: [:0]const u8) !void {
    if (self.observe) |observe| try observe(self, self.dir.handle, .{ .before_unlink = path });
    _ = try result(linux.unlinkat(self.dir.handle, path, 0));
    if (self.observe) |observe| try observe(self, self.dir.handle, .{ .unlinked = path });
}

pub fn listDir(self: *PosixStorage, allocator: std.mem.Allocator) ![]Storage.Name {
    const fd: File = @intCast(try result(linux.openat(self.dir.handle, ".", .{
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0)));
    defer _ = linux.close(fd);

    var names: std.ArrayList(Storage.Name) = .empty;
    errdefer names.deinit(allocator);

    var buffer: [4096]u8 = undefined;
    while (true) {
        const len = try result(linux.getdents64(fd, &buffer, buffer.len));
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
    _ = try result(linux.fsync(self.dir.handle));
}

pub fn lockExclusive(_: *PosixStorage, file: File) !void {
    _ = try result(linux.flock(file, std.posix.LOCK.EX | std.posix.LOCK.NB));
}

pub fn unlock(_: *PosixStorage, file: File) !void {
    _ = try result(linux.flock(file, std.posix.LOCK.UN));
}
