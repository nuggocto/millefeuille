const std = @import("std");
const mf = @import("millefeuille");
const Vfs = @import("sqlite");
const c = Vfs.c;
const Store = mf.RemoteStore;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const print = std.debug.print;

const usage =
    \\millefeuille-wipe-drill [--mode delete|wal] [--ops 40] [--wipes 5] [--seed 1]
    \\  [--blocks 1024] [--compact-after 8] [--mock] [--delay-ms 0]
    \\  [--s3-endpoint URL --bucket B --prefix P [--timeout-ms N] [--keep-objects]]
    \\S3 reads R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY, plus optional R2_SESSION_TOKEN and R2_REGION.
    \\
;

const Options = struct {
    mode: Vfs.Mode = .wal_exclusive,
    ops: usize = 40,
    wipes: usize = 5,
    seed: u64 = 1,
    blocks: u32 = 1024,
    compact_after: usize = 8,
    delay_ms: u32 = 0,
    endpoint: ?[]const u8 = null,
    bucket: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    keep: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        const eql = std.mem.eql;
        const number = std.fmt.parseInt;
        var options: Options = .{};
        var mock = false;
        var i: usize = 0;
        while (i < args.len) {
            const key = args[i];
            i += 1;
            if (eql(u8, key, "--keep-objects")) {
                options.keep = true;
                continue;
            }
            if (eql(u8, key, "--mock")) {
                mock = true;
                continue;
            }

            if (i == args.len or args[i].len == 0) return error.MissingValue;
            const value = args[i];
            i += 1;
            if (eql(u8, key, "--mode")) {
                if (eql(u8, value, "wal")) {
                    options.mode = .wal_exclusive;
                } else if (eql(u8, value, "delete")) {
                    options.mode = .delete_extra;
                } else return error.InvalidMode;
            } else if (eql(u8, key, "--ops")) {
                options.ops = try number(usize, value, 10);
            } else if (eql(u8, key, "--wipes")) {
                options.wipes = try number(usize, value, 10);
            } else if (eql(u8, key, "--seed")) {
                options.seed = try number(u64, value, 10);
            } else if (eql(u8, key, "--blocks")) {
                options.blocks = try number(u32, value, 10);
            } else if (eql(u8, key, "--compact-after")) {
                options.compact_after = try number(usize, value, 10);
            } else if (eql(u8, key, "--delay-ms")) {
                options.delay_ms = try number(u32, value, 10);
            } else if (eql(u8, key, "--s3-endpoint")) {
                options.endpoint = value;
            } else if (eql(u8, key, "--bucket")) {
                options.bucket = value;
            } else if (eql(u8, key, "--prefix")) {
                options.prefix = value;
            } else if (eql(u8, key, "--timeout-ms")) {
                options.timeout_ms = try number(u32, value, 10);
            } else return error.UnknownOption;
        }

        if (options.ops == 0 or options.wipes > options.ops or options.compact_after == 0 or options.blocks < 2)
            return error.InvalidSchedule;
        if (options.endpoint != null) {
            if (mock or options.delay_ms != 0 or options.bucket == null or options.prefix == null or options.timeout_ms == 0)
                return error.InvalidS3Options;
        } else if (options.keep or options.bucket != null or options.prefix != null or options.timeout_ms != null)
            return error.MissingEndpoint;
        return options;
    }
};

fn randomName(io: Io) !["millefeuille-wipe-".len + 24]u8 {
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    return "millefeuille-wipe-".* ++ std.fmt.bytesToHex(nonce, .lower);
}

const Scratch = struct {
    const marker = "wipe-scratch.mf";
    const Name = ["millefeuille-wipe-".len + 24]u8;

    tmp: Io.Dir,
    name: Name,

    fn create(io: Io, tmp: Io.Dir) !Scratch {
        const name = try randomName(io);
        try tmp.createDir(io, &name, .fromMode(0o700));
        const dir = try tmp.openDir(io, &name, .{ .follow_symlinks = false });
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = marker, .data = &name, .flags = .{ .exclusive = true } });
        return .{ .tmp = tmp, .name = name };
    }

    fn wipe(self: *const Scratch, io: Io) !void {
        const dir = try self.tmp.openDir(io, &self.name, .{ .follow_symlinks = false });
        defer dir.close(io);

        var buf: [@sizeOf(Name) + 1]u8 = undefined;
        const contents = try dir.readFile(io, marker, &buf);
        if (!std.mem.eql(u8, contents, &self.name)) return error.InvalidScratchMarker;
        try dir.deleteFile(io, marker);
        try self.tmp.deleteDir(io, &self.name);
    }
};

const DrillStore = struct {
    inner: Store,
    delay_ms: u32,
    allocator: Allocator,
    keys: std.StringHashMapUnmanaged(void) = .empty,
    mutex: Io.Mutex = .init,

    fn store(self: *DrillStore) Store {
        return .{
            .context = self,
            .io = self.inner.io,
            .vtable = &.{ .putConditional = put, .getWithEtag = get, .delete = remove },
        };
    }

    fn delay(self: *DrillStore) !void {
        if (self.delay_ms != 0) try Io.sleep(self.inner.io, .fromMilliseconds(self.delay_ms), .awake);
    }

    fn track(self: *DrillStore, key: []const u8) !void {
        self.mutex.lockUncancelable(self.inner.io);
        defer self.mutex.unlock(self.inner.io);

        if (self.keys.contains(key)) return;
        const copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(copy);
        try self.keys.put(self.allocator, copy, {});
    }

    fn put(ctx: *anyopaque, allocator: Allocator, key: []const u8, data: []const u8, condition: mf.R2.Condition) ![]u8 {
        const self: *DrillStore = @ptrCast(@alignCast(ctx));
        try self.delay();
        try self.track(key);
        return self.inner.putConditional(allocator, key, data, condition);
    }

    fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) !Store.Object {
        const self: *DrillStore = @ptrCast(@alignCast(ctx));
        try self.delay();
        return self.inner.getWithEtag(allocator, key);
    }

    fn remove(ctx: *anyopaque, key: []const u8) !void {
        const self: *DrillStore = @ptrCast(@alignCast(ctx));
        try self.delay();
        try self.inner.delete(key);

        self.mutex.lockUncancelable(self.inner.io);
        defer self.mutex.unlock(self.inner.io);
        if (self.keys.fetchRemove(key)) |entry| self.allocator.free(entry.key);
    }

    fn finish(self: *DrillStore, keep: bool) !void {
        defer self.keys.deinit(self.allocator);
        var failures: usize = 0;
        var keys = self.keys.keyIterator();
        while (keys.next()) |key| {
            defer self.allocator.free(key.*);
            if (!keep) self.inner.delete(key.*) catch |err| {
                print("cleanup failed for {s} ({t})\n", .{ key.*, err });
                failures += 1;
            };
        }
        if (failures != 0) return error.CleanupFailed;
    }
};

fn verify(db: Vfs.Db, expected: []const i64) !void {
    try Vfs.expectText(db, "PRAGMA integrity_check", "ok");
    const stmt = try Vfs.prepare(db, "SELECT id, value FROM acknowledged ORDER BY id");
    defer _ = c.sqlite3_finalize(stmt);

    for (expected, 1..) |value, id| {
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW or c.sqlite3_column_int64(stmt, 0) != id or
            c.sqlite3_column_int64(stmt, 1) != value) return error.AcknowledgedRowMismatch;
    }
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.UnexpectedRows;
}

fn elapsed(io: Io, start: Io.Timestamp) u64 {
    return @intCast(start.durationTo(.now(io, .awake)).toNanoseconds());
}

fn openDatabase(vfs: *Vfs, allocator: Allocator, store: Store, options: Options, epoch: usize) !Vfs.Db {
    const config = mf.Remote.Config{
        .volume_id = 1,
        .owner_id = epoch + 1,
        .block_count = options.blocks,
        .compact_after_deltas = options.compact_after,
    };
    const remote = if (epoch == 0)
        try mf.Remote.create(allocator, store, config)
    else
        try mf.Remote.takeover(allocator, store, config);
    errdefer remote.abandon();

    try vfs.register(remote, "wipe-drill");
    errdefer vfs.unregister();
    return vfs.open("drill.db", options.mode);
}

fn run(allocator: Allocator, store: Store, options: Options) !void {
    const io = store.io;
    const tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);

    const values = try allocator.alloc(i64, options.ops);
    defer allocator.free(values);
    const latency = try allocator.alloc(u64, options.ops);
    defer allocator.free(latency);
    var prng = std.Random.DefaultPrng.init(options.seed);
    const random = prng.random();
    for (values) |*value| value.* = random.int(i64);

    var acknowledged: usize = 0;
    var total_ns: u64 = 0;
    var batches: u64 = 0;
    for (0..options.wipes + 1) |epoch| {
        const scratch = try Scratch.create(io, tmp);
        var wiping = false;
        errdefer if (!wiping) scratch.wipe(io) catch |err| print("scratch cleanup failed ({t})\n", .{err});

        {
            const start = Io.Timestamp.now(io, .awake);
            var vfs: Vfs = undefined;
            const db = try openDatabase(&vfs, allocator, store, options, epoch);
            defer vfs.abandon(db);
            const remote = vfs.files.remote;
            errdefer if (vfs.last_error) |err| print("VFS failed ({t})\n", .{err});

            if (epoch == 0) {
                try Vfs.exec(db, "CREATE TABLE acknowledged(id INTEGER PRIMARY KEY, value INTEGER NOT NULL)");
            } else {
                const cold_ns = elapsed(io, start);
                try verify(db, values[0..acknowledged]);
                print("wipe={d} verified={d} integrity=ok cold_us={d} cold_gets={d}\n", .{
                    epoch, acknowledged, cold_ns / 1000, remote.stats.cold_start_gets,
                });
            }

            const stmt = try Vfs.prepare(db, "INSERT INTO acknowledged VALUES(?, ?)");
            defer _ = c.sqlite3_finalize(stmt);
            const before = remote.stats.batches;
            while (acknowledged < options.ops) {
                if (c.sqlite3_bind_int64(stmt, 1, @intCast(acknowledged + 1)) != c.SQLITE_OK or
                    c.sqlite3_bind_int64(stmt, 2, values[acknowledged]) != c.SQLITE_OK) return error.BindFailed;

                const began = Io.Timestamp.now(io, .awake);
                if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.CommitFailed;
                const ns = elapsed(io, began);
                latency[acknowledged] = ns;
                total_ns += ns;
                acknowledged += 1;
                if (c.sqlite3_reset(stmt) != c.SQLITE_OK) return error.ResetFailed;

                const remaining = options.ops - acknowledged;
                const wipes_left = options.wipes - epoch;
                if (wipes_left > 1 and random.uintLessThan(usize, remaining) < wipes_left - 1) break;
            }
            batches += remote.stats.batches - before;
            if (options.wipes == 0) try verify(db, values);
        }
        wiping = true;
        try scratch.wipe(io);
    }

    std.mem.sort(u64, latency, {}, std.sort.asc(u64));
    const tps = @as(f64, @floatFromInt(acknowledged)) * std.time.ns_per_s / @as(f64, @floatFromInt(@max(total_ns, 1)));
    const p50 = latency[(latency.len - 1) / 2];
    const p95 = latency[latency.len - 1 - latency.len / 20];
    print("acknowledged={d} lost=0 integrity=ok commit_batches={d} commit_us_p50={d} p95={d} max={d} tps={d:.2}\n", .{
        acknowledged, batches,                         p50 / 1000,
        p95 / 1000,   latency[latency.len - 1] / 1000, tps,
    });
}

fn report(stats: anytype) void {
    print("puts={d} gets={d} deletes={d} bytes_uploaded={d} bytes_downloaded={d}\n", .{
        stats.puts, stats.gets, stats.deletes, stats.bytes_uploaded, stats.bytes_downloaded,
    });
}

fn execute(allocator: Allocator, inner: Store, options: Options) !void {
    var drill = DrillStore{ .inner = inner, .allocator = allocator, .delay_ms = options.delay_ms };
    const result = run(allocator, drill.store(), options);
    try drill.finish(options.keep);
    try result;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        print("{s}", .{usage});
        return;
    }
    const options = Options.parse(args[1..]) catch |err| {
        print("{s}", .{usage});
        return err;
    };

    const mode = if (options.mode == .delete_extra) "delete" else "wal";
    print("mode={s} ops={d} wipes={d} seed={d} blocks={d} compact_after={d}\n", .{
        mode,         options.ops,    options.wipes,
        options.seed, options.blocks, options.compact_after,
    });

    const endpoint = options.endpoint orelse {
        var mock = mf.MockRemoteStore.init(init.gpa, init.io);
        defer mock.deinit();
        defer report(mock.stats());
        return execute(init.gpa, mock.store(), options);
    };

    const namespace = try mf.R2.Namespace.init(options.bucket.?, options.prefix.?);
    const name = try randomName(init.io);
    const prefix = try std.mem.concat(arena, u8, &.{ namespace.prefix, "/", &name });
    print("S3 prefix {s}/{s}/ keep_objects={}\n", .{ namespace.bucket, prefix, options.keep });
    const env = init.environ_map;
    var backend = try mf.R2.S3Store.init(.{
        .allocator = init.gpa,
        .io = init.io,
        .endpoint = endpoint,
        .bucket = namespace.bucket,
        .prefix = prefix,
        .access_key_id = env.get("R2_ACCESS_KEY_ID") orelse return error.MissingAccessKey,
        .secret_access_key = env.get("R2_SECRET_ACCESS_KEY") orelse return error.MissingSecretKey,
        .session_token = env.get("R2_SESSION_TOKEN"),
        .region = env.get("R2_REGION") orelse "auto",
        .timeout_ms = options.timeout_ms,
    });
    defer backend.deinit();
    defer report(backend.stats);
    try execute(init.gpa, backend.remoteStore(), options);
}

test "the drill cleans up an object whose successful PUT reply was lost" {
    const testing = std.testing;
    var mock = mf.MockRemoteStore.init(testing.allocator, testing.io);
    defer mock.deinit();
    mock.inject(.drop_put_reply_after_commit, "head");
    try testing.expectError(error.OutcomeUnknown, execute(testing.allocator, mock.store(), .{ .blocks = 16 }));
    try testing.expectEqual(0, mock.count());
}

test "a mismatched scratch marker prevents removal" {
    const testing = std.testing;
    const io = testing.io;
    const tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);
    const scratch = try Scratch.create(io, tmp);
    const dir = try tmp.openDir(io, &scratch.name, .{ .follow_symlinks = false });
    defer dir.close(io);

    try dir.writeFile(io, .{ .sub_path = Scratch.marker, .data = "wrong" });
    try testing.expectError(error.InvalidScratchMarker, scratch.wipe(io));
    try dir.writeFile(io, .{ .sub_path = Scratch.marker, .data = &scratch.name });
    try scratch.wipe(io);
}
