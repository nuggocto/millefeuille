const std = @import("std");
const mf = @import("millefeuille");
pub const c = @import("sqlite3");
pub const Files = @import("vfile.zig");
pub const Mode = enum { delete_extra, wal_exclusive };
pub const Db = *c.sqlite3;

const Vfs = @This();
const Raw = [*c]c.sqlite3_vfs;
const RawFile = [*c]c.sqlite3_file;
const File = extern struct {
    base: c.sqlite3_file,
    vfs: *Vfs,
    handle: Files.Handle,
    generation: u32,
    flags: c_int,
    lock: c_int = c.SQLITE_LOCK_NONE,

    fn from(raw: RawFile) *File {
        return @ptrCast(@alignCast(raw));
    }
};

raw: c.sqlite3_vfs,
files: Files,
main_open: bool = false,
last_error: ?anyerror = null,

pub fn register(self: *Vfs, remote: *mf.Remote, name: [:0]const u8) !void {
    if (name.len == 0 or c.sqlite3_vfs_find(name.ptr) != null) return error.InvalidVfsName;

    self.* = .{
        .files = try Files.init(remote),
        .raw = .{
            .iVersion = 2,
            .szOsFile = @sizeOf(File),
            .mxPathname = Files.max_name,
            .zName = name.ptr,
            .pAppData = self,
            .xOpen = xOpen,
            .xDelete = xDelete,
            .xAccess = xAccess,
            .xFullPathname = xFullPathname,
            .xRandomness = xRandomness,
            .xSleep = xSleep,
            .xCurrentTime = xCurrentTime,
            .xGetLastError = xGetLastError,
            .xCurrentTimeInt64 = xCurrentTimeInt64,
        },
    };
    errdefer self.files.deinit();

    if (c.sqlite3_vfs_register(&self.raw, 0) != c.SQLITE_OK) return error.RegistrationFailed;
}

pub fn unregister(self: *Vfs) void {
    std.debug.assert(!self.main_open);
    _ = c.sqlite3_vfs_unregister(&self.raw);
    self.files.deinit();
}

pub fn open(self: *Vfs, name: [:0]const u8, mode: Mode) !Db {
    var db: ?Db = null;
    errdefer if (db) |conn| close(conn);

    const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE;
    if (c.sqlite3_open_v2(name.ptr, &db, flags, self.raw.zName) != c.SQLITE_OK) {
        return error.OpenFailed;
    }
    const conn = db.?;
    switch (mode) {
        .delete_extra => {
            try expectText(conn, "PRAGMA journal_mode=DELETE", "delete");
            try exec(conn, "PRAGMA synchronous=EXTRA");
        },
        .wal_exclusive => {
            try expectText(conn, "PRAGMA locking_mode=EXCLUSIVE", "exclusive");
            try expectText(conn, "PRAGMA journal_mode=WAL", "wal");
            try exec(conn, "PRAGMA synchronous=FULL");
        },
    }
    return conn;
}

pub fn close(db: Db) void {
    const rc = c.sqlite3_close_v2(db);
    std.debug.assert(rc == c.SQLITE_OK);
}

pub fn abandon(self: *Vfs, db: Db) void {
    self.files.failed = true;
    close(db);
    const remote = self.files.remote;
    self.unregister();
    remote.abandon();
}

pub fn exec(db: Db, sql: [:0]const u8) !void {
    if (c.sqlite3_exec(db, sql.ptr, null, null, null) != c.SQLITE_OK) return error.SqliteFailed;
}

pub fn prepare(db: Db, sql: [:0]const u8) !*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) {
        return error.PrepareFailed;
    }
    return stmt orelse error.EmptyStatement;
}

pub fn expectText(db: Db, sql: [:0]const u8, expected: []const u8) !void {
    const stmt = try prepare(db, sql);
    defer _ = c.sqlite3_finalize(stmt);

    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.MissingResult;

    const value = c.sqlite3_column_text(stmt, 0);
    if (value == null or !std.mem.eql(u8, std.mem.span(value), expected)) {
        return error.UnexpectedResult;
    }
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.UnexpectedResult;
}

fn from(raw: Raw) *Vfs {
    return @ptrCast(@alignCast(raw.*.pAppData.?));
}

fn failure(self: *Vfs, err: anyerror, code: c_int) c_int {
    self.last_error = err;
    return switch (err) {
        error.NoSpaceLeft, error.OutOfBounds, error.UnackedLimitExceeded => c.SQLITE_FULL,
        error.OutOfMemory => c.SQLITE_NOMEM,
        else => code,
    };
}

fn xOpen(
    raw: Raw,
    path: [*c]const u8,
    output: RawFile,
    flags: c_int,
    out_flags: [*c]c_int,
) callconv(.c) c_int {
    output.*.pMethods = null;
    const self = from(raw);
    const main = flags & c.SQLITE_OPEN_MAIN_DB != 0;
    if (main and self.main_open) return c.SQLITE_BUSY;

    var temp: [32]u8 = undefined;
    const name = if (path != null) std.mem.span(path) else blk: {
        var nonce: [12]u8 = undefined;
        self.files.remote.store.io.random(&nonce);
        const hex = std.fmt.bytesToHex(nonce, .lower);
        break :blk std.fmt.bufPrint(&temp, "tmp-{s}", .{hex}) catch unreachable;
    };
    if (flags & c.SQLITE_OPEN_EXCLUSIVE != 0 and self.files.exists(name)) return c.SQLITE_CANTOPEN;

    const open_mode: Files.OpenMode = if (flags & c.SQLITE_OPEN_CREATE != 0)
        .create
    else
        .existing;
    const handle = self.files.open(name, open_mode) catch |err| {
        if (err == error.FileNotFound) return c.SQLITE_CANTOPEN;
        return self.failure(err, c.SQLITE_CANTOPEN);
    };
    const generation = self.files.acquireHandle(handle);

    File.from(output).* = .{
        .base = .{ .pMethods = &methods },
        .vfs = self,
        .handle = handle,
        .generation = generation,
        .flags = flags,
    };
    if (main) self.main_open = true;
    if (out_flags != null) out_flags.* = flags;
    return c.SQLITE_OK;
}

fn xDelete(raw: Raw, path: [*c]const u8, sync_dir: c_int) callconv(.c) c_int {
    if (path == null) return c.SQLITE_IOERR_DELETE;

    const self = from(raw);
    const sync_mode: Files.DeleteSync = if (sync_dir != 0) .sync_dir else .deferred;
    self.files.delete(std.mem.span(path), sync_mode) catch |err| {
        if (err == error.FileNotFound) return c.SQLITE_IOERR_DELETE_NOENT;
        return self.failure(err, c.SQLITE_IOERR_DELETE);
    };
    return c.SQLITE_OK;
}

fn xAccess(raw: Raw, path: [*c]const u8, _: c_int, result: [*c]c_int) callconv(.c) c_int {
    if (path == null or result == null) return c.SQLITE_IOERR_ACCESS;
    result.* = @intFromBool(from(raw).files.exists(std.mem.span(path)));
    return c.SQLITE_OK;
}

fn xFullPathname(_: Raw, path: [*c]const u8, capacity: c_int, out: [*c]u8) callconv(.c) c_int {
    if (path == null or out == null or capacity <= 0) return c.SQLITE_CANTOPEN;
    const name = std.mem.span(path);
    if (@as(usize, @intCast(capacity)) <= name.len or name.len > Files.max_name) {
        return c.SQLITE_CANTOPEN;
    }
    @memcpy(out[0 .. name.len + 1], name.ptr[0 .. name.len + 1]);
    return c.SQLITE_OK;
}

fn xRandomness(raw: Raw, count: c_int, out: [*c]u8) callconv(.c) c_int {
    if (count <= 0 or out == null) return 0;
    from(raw).files.remote.store.io.random(out[0..@intCast(count)]);
    return count;
}

fn xSleep(raw: Raw, us: c_int) callconv(.c) c_int {
    if (us <= 0) return 0;
    std.Io.sleep(from(raw).files.remote.store.io, .fromMicroseconds(us), .awake) catch return 0;
    return us;
}

fn xCurrentTimeInt64(raw: Raw, out: [*c]i64) callconv(.c) c_int {
    const now = std.Io.Timestamp.now(from(raw).files.remote.store.io, .real);
    out.* = now.toMilliseconds() + 210866760000000;
    return c.SQLITE_OK;
}

fn xCurrentTime(raw: Raw, out: [*c]f64) callconv(.c) c_int {
    var millis: i64 = undefined;
    _ = xCurrentTimeInt64(raw, &millis);
    out.* = @as(f64, @floatFromInt(millis)) / std.time.ms_per_day;
    return c.SQLITE_OK;
}

fn xGetLastError(raw: Raw, capacity: c_int, out: [*c]u8) callconv(.c) c_int {
    if (capacity <= 0) return 1;
    const message = if (from(raw).last_error) |err| @errorName(err) else "";
    const n = @min(message.len, @as(usize, @intCast(capacity - 1)));
    @memcpy(out[0..n], message[0..n]);
    out[n] = 0;
    return @intFromBool(n < message.len);
}

const methods: c.sqlite3_io_methods = .{
    .iVersion = 1,
    .xClose = xClose,
    .xRead = xRead,
    .xWrite = xWrite,
    .xTruncate = xTruncate,
    .xSync = xSync,
    .xFileSize = xFileSize,
    .xLock = xLock,
    .xUnlock = xUnlock,
    .xCheckReservedLock = xCheckReservedLock,
    .xFileControl = xFileControl,
    .xSectorSize = xSectorSize,
    .xDeviceCharacteristics = xDeviceCharacteristics,
};

fn xClose(raw: RawFile) callconv(.c) c_int {
    const file = File.from(raw);
    const self = file.vfs;
    raw.*.pMethods = null;
    if (file.flags & c.SQLITE_OPEN_MAIN_DB != 0) self.main_open = false;

    const release_mode: Files.ReleaseMode = if (file.flags & c.SQLITE_OPEN_DELETEONCLOSE != 0)
        .delete_on_close
    else
        .keep;
    self.files.releaseHandle(file.handle, file.generation, release_mode) catch |err| {
        return self.failure(err, c.SQLITE_IOERR_DELETE);
    };
    return c.SQLITE_OK;
}

fn xRead(raw: RawFile, ptr: ?*anyopaque, amount: c_int, offset: i64) callconv(.c) c_int {
    if (offset < 0 or amount < 0) return c.SQLITE_IOERR_READ;
    if (amount == 0) return c.SQLITE_OK;
    const base = ptr orelse return c.SQLITE_IOERR_READ;
    const file = File.from(raw);
    const dest = @as([*]u8, @ptrCast(base))[0..@intCast(amount)];
    const n = file.vfs.files.read(file.handle, @intCast(offset), dest) catch |err|
        return file.vfs.failure(err, c.SQLITE_IOERR_READ);
    return if (n == dest.len) c.SQLITE_OK else c.SQLITE_IOERR_SHORT_READ;
}

fn xWrite(raw: RawFile, ptr: ?*const anyopaque, amount: c_int, offset: i64) callconv(.c) c_int {
    if (offset < 0 or amount < 0) return c.SQLITE_IOERR_WRITE;
    const file = File.from(raw);
    if (file.flags & c.SQLITE_OPEN_READONLY != 0) return c.SQLITE_READONLY;
    if (amount == 0) return c.SQLITE_OK;
    const base = ptr orelse return c.SQLITE_IOERR_WRITE;
    const src = @as([*]const u8, @ptrCast(base))[0..@intCast(amount)];
    file.vfs.files.write(file.handle, @intCast(offset), src) catch |err|
        return file.vfs.failure(err, c.SQLITE_IOERR_WRITE);
    return c.SQLITE_OK;
}

fn xTruncate(raw: RawFile, size: i64) callconv(.c) c_int {
    if (size < 0) return c.SQLITE_IOERR_TRUNCATE;
    const file = File.from(raw);
    if (file.flags & c.SQLITE_OPEN_READONLY != 0) return c.SQLITE_READONLY;
    file.vfs.files.truncate(file.handle, @intCast(size)) catch |err|
        return file.vfs.failure(err, c.SQLITE_IOERR_TRUNCATE);
    return c.SQLITE_OK;
}

fn xSync(raw: RawFile, _: c_int) callconv(.c) c_int {
    const file = File.from(raw);
    file.vfs.files.sync() catch |err| return file.vfs.failure(err, c.SQLITE_IOERR_FSYNC);
    return c.SQLITE_OK;
}

fn xFileSize(raw: RawFile, size: [*c]i64) callconv(.c) c_int {
    if (size == null) return c.SQLITE_IOERR_FSTAT;
    const file = File.from(raw);
    size.* = @intCast(file.vfs.files.fileSize(file.handle));
    return c.SQLITE_OK;
}

fn xLock(raw: RawFile, level: c_int) callconv(.c) c_int {
    const file = File.from(raw);
    if (level > file.lock) file.lock = level;
    return c.SQLITE_OK;
}

fn xUnlock(raw: RawFile, level: c_int) callconv(.c) c_int {
    const file = File.from(raw);
    if (level < file.lock) file.lock = level;
    return c.SQLITE_OK;
}

fn xCheckReservedLock(raw: RawFile, result: [*c]c_int) callconv(.c) c_int {
    if (result == null) return c.SQLITE_IOERR_CHECKRESERVEDLOCK;
    result.* = @intFromBool(File.from(raw).lock >= c.SQLITE_LOCK_RESERVED);
    return c.SQLITE_OK;
}

fn xFileControl(_: RawFile, op: c_int, _: ?*anyopaque) callconv(.c) c_int {
    return switch (op) {
        c.SQLITE_FCNTL_SYNC, c.SQLITE_FCNTL_COMMIT_PHASETWO, c.SQLITE_FCNTL_SIZE_HINT => c.SQLITE_OK,
        else => c.SQLITE_NOTFOUND,
    };
}

fn xSectorSize(_: RawFile) callconv(.c) c_int {
    return @sizeOf(mf.Remote.Block);
}

fn xDeviceCharacteristics(_: RawFile) callconv(.c) c_int {
    return 0;
}

test {
    _ = @import("vfs_test.zig");
}
