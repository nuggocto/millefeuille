const std = @import("std");
const mf = @import("millefeuille");
const Vfs = @import("sqlite");
const c = Vfs.c;
const Store = mf.RemoteStore;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const print = std.debug.print;

fn printMetrics(comptime fmt: []const u8, args: anytype) void {
    if (!@import("builtin").is_test) print(fmt, args);
}

const usage =
    \\millefeuille-wipe-drill [--mode delete|wal] [--ops 40] [--wipes 5] [--seed 1]
    \\  [--blocks 1024] [--compact-after 8] [--payload-bytes 0] [--mock] [--delay-ms 0]
    \\  [--cache-bytes N] [--sync-compaction]
    \\  [--s3-endpoint URL --bucket B --prefix P [--timeout-ms N] [--keep-objects] [--probe-s3]]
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
    cache_bytes: ?usize = null,
    async_compaction: bool = true,
    payload_bytes: usize = 0,
    probe_s3: bool = false,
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
            if (eql(u8, key, "--probe-s3")) {
                options.probe_s3 = true;
                continue;
            }
            if (eql(u8, key, "--sync-compaction")) {
                options.async_compaction = false;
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
            } else if (eql(u8, key, "--cache-bytes")) {
                options.cache_bytes = try number(usize, value, 10);
            } else if (eql(u8, key, "--payload-bytes")) {
                options.payload_bytes = try number(usize, value, 10);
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
        } else if (options.probe_s3 or options.keep or options.bucket != null or options.prefix != null or options.timeout_ms != null)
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

fn fillPayload(payload: []u8, value: i64) void {
    var prng = std.Random.DefaultPrng.init(@bitCast(value));
    prng.random().bytes(payload);
}

fn bindRow(stmt: *c.sqlite3_stmt, id: usize, value: i64, payload: []u8) !void {
    if (c.sqlite3_bind_int64(stmt, 1, @intCast(id)) != c.SQLITE_OK or
        c.sqlite3_bind_int64(stmt, 2, value) != c.SQLITE_OK) return error.BindFailed;

    if (payload.len == 0) return;
    fillPayload(payload, value);
    if (c.sqlite3_bind_blob64(stmt, 3, payload.ptr, payload.len, c.SQLITE_TRANSIENT) != c.SQLITE_OK)
        return error.BindFailed;
}

fn verify(db: Vfs.Db, expected: []const i64, payload: []u8) !void {
    try Vfs.expectText(db, "PRAGMA integrity_check", "ok");
    const stmt = try Vfs.prepare(db, if (payload.len == 0)
        "SELECT id, value FROM acknowledged ORDER BY id"
    else
        "SELECT id, value, payload FROM acknowledged ORDER BY id");
    defer _ = c.sqlite3_finalize(stmt);

    for (expected, 1..) |value, id| {
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW or c.sqlite3_column_int64(stmt, 0) != id or
            c.sqlite3_column_int64(stmt, 1) != value) return error.AcknowledgedRowMismatch;

        if (payload.len != 0) {
            if (c.sqlite3_column_type(stmt, 2) != c.SQLITE_BLOB or
                c.sqlite3_column_bytes(stmt, 2) != payload.len) return error.PayloadMismatch;
            const bytes: [*]const u8 = @ptrCast(c.sqlite3_column_blob(stmt, 2) orelse return error.PayloadMismatch);
            fillPayload(payload, value);
            if (!std.mem.eql(u8, bytes[0..payload.len], payload)) return error.PayloadMismatch;
        }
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
        .cache_bytes = options.cache_bytes,
        .async_compaction = options.async_compaction,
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
    const cold = try allocator.alloc(u64, options.wipes);
    defer allocator.free(cold);
    const payload = try allocator.alloc(u8, options.payload_bytes);
    defer allocator.free(payload);

    var prng = std.Random.DefaultPrng.init(options.seed);
    const random = prng.random();
    for (values) |*value| value.* = random.int(i64);

    var acknowledged: usize = 0;
    var total_ns: u64 = 0;
    var batches: u64 = 0;
    var live_blocks: usize = 0;
    var resident_blocks: usize = 0;
    var totals: mf.Remote.Stats = .{};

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
                try Vfs.exec(db, if (payload.len == 0)
                    "CREATE TABLE acknowledged(id INTEGER PRIMARY KEY, value INTEGER NOT NULL)"
                else
                    "CREATE TABLE acknowledged(id INTEGER PRIMARY KEY, value INTEGER NOT NULL, payload BLOB NOT NULL);" ++
                        "CREATE INDEX idx_acknowledged_value ON acknowledged(value);");
            } else {
                const cold_ns = elapsed(io, start);
                cold[epoch - 1] = cold_ns;
                try verify(db, values[0..acknowledged], payload);
                printMetrics("wipe={d} verified={d} integrity=ok cold_us={d} cold_gets={d}\n", .{
                    epoch, acknowledged, cold_ns / 1000, remote.stats.cold_start_gets,
                });
            }

            const stmt = try Vfs.prepare(db, if (payload.len == 0)
                "INSERT INTO acknowledged VALUES(?, ?)"
            else
                "INSERT INTO acknowledged VALUES(?, ?, ?)");
            defer _ = c.sqlite3_finalize(stmt);
            const before = remote.stats.batches;
            while (acknowledged < options.ops) {
                try bindRow(stmt, acknowledged + 1, values[acknowledged], payload);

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
            live_blocks = remote.liveBlocks();
            if (options.wipes == 0) try verify(db, values, payload);

            resident_blocks = remote.residentBlocks();
            totals.cache_hits += remote.stats.cache_hits;
            totals.cache_misses += remote.stats.cache_misses;
            totals.cache_evictions += remote.stats.cache_evictions;
            totals.compactions += remote.stats.compactions;
        }
        wiping = true;
        try scratch.wipe(io);
    }

    std.mem.sort(u64, latency, {}, std.sort.asc(u64));
    std.mem.sort(u64, cold, {}, std.sort.asc(u64));
    const tps = @as(f64, @floatFromInt(acknowledged)) * std.time.ns_per_s / @as(f64, @floatFromInt(@max(total_ns, 1)));
    const p50 = latency[(latency.len - 1) / 2];
    const p95 = latency[latency.len - 1 - latency.len / 20];
    const p99 = latency[latency.len - 1 - latency.len / 100];
    const cold_p50 = if (cold.len == 0) 0 else cold[(cold.len - 1) / 2];
    const cold_max = if (cold.len == 0) 0 else cold[cold.len - 1];

    printMetrics("acknowledged={d} lost=0 integrity=ok commit_batches={d} commit_us_p50={d} p95={d} p99={d} max={d} " ++
        "tps={d:.2} live_blocks={d} resident_blocks={d} cache_hits={d} cache_misses={d} cache_evictions={d} " ++
        "compactions={d} cold_us_p50={d} cold_us_max={d}\n", .{
        acknowledged,
        batches,
        p50 / 1000,
        p95 / 1000,
        p99 / 1000,
        latency[latency.len - 1] / 1000,
        tps,
        live_blocks,
        resident_blocks,
        totals.cache_hits,
        totals.cache_misses,
        totals.cache_evictions,
        totals.compactions,
        cold_p50 / 1000,
        cold_max / 1000,
    });
}

fn report(stats: anytype) void {
    print("puts={d} gets={d} deletes={d} bytes_uploaded={d} bytes_downloaded={d}\n", .{
        stats.puts, stats.gets, stats.deletes, stats.bytes_uploaded, stats.bytes_downloaded,
    });
}

fn expectRejectedPut(allocator: Allocator, store: Store, condition: mf.R2.Condition, expected: anyerror) !void {
    const etag = store.putConditional(allocator, "head", "rejected", condition) catch |err| {
        if (err == expected) return;
        return err;
    };
    allocator.free(etag);
    return error.ConditionalWriteAccepted;
}

fn probeS3(allocator: Allocator, store: Store) !void {
    const io = store.io;
    var start = Io.Timestamp.now(io, .awake);
    const first = try store.putConditional(allocator, "head", "first", .if_absent);
    defer allocator.free(first);
    const put_us = elapsed(io, start) / 1000;
    if (first.len == 0) return error.MissingETag;

    start = .now(io, .awake);
    try expectRejectedPut(allocator, store, .if_absent, error.ObjectAlreadyExists);
    const conflict_us = elapsed(io, start) / 1000;

    start = .now(io, .awake);
    const current = try store.getWithEtag(allocator, "head");
    defer current.deinit(allocator);
    const get_us = elapsed(io, start) / 1000;
    if (!std.mem.eql(u8, current.data, "first") or !std.mem.eql(u8, current.etag, first))
        return error.ProbeReadMismatch;

    start = .now(io, .awake);
    try expectRejectedPut(allocator, store, .{ .if_match = "\"stale-etag\"" }, error.PreconditionFailed);
    const stale_us = elapsed(io, start) / 1000;

    start = .now(io, .awake);
    const second = try store.putConditional(allocator, "head", "second", .{ .if_match = current.etag });
    defer allocator.free(second);
    const cas_us = elapsed(io, start) / 1000;
    if (second.len == 0 or std.mem.eql(u8, second, first)) return error.ProbeETagUnchanged;

    start = .now(io, .awake);
    try store.delete("head");
    const delete_us = elapsed(io, start) / 1000;
    if (store.getWithEtag(allocator, "head")) |remaining| {
        remaining.deinit(allocator);
        try store.delete("head");
        return error.ProbeObjectStillExists;
    } else |err| {
        if (err != error.ObjectNotFound) return err;
    }

    printMetrics("probe_put_absent_us={d} probe_conflict_us={d} probe_get_us={d} " ++
        "probe_stale_cas_us={d} probe_cas_us={d} probe_delete_us={d}\n", .{
        put_us, conflict_us, get_us, stale_us, cas_us, delete_us,
    });
}

fn execute(allocator: Allocator, inner: Store, options: Options) !void {
    var drill = DrillStore{ .inner = inner, .allocator = allocator, .delay_ms = options.delay_ms };
    const result = if (options.probe_s3)
        probeS3(allocator, drill.store())
    else
        run(allocator, drill.store(), options);
    try drill.finish(options.keep and !options.probe_s3);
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
    if (!options.probe_s3) print("mode={s} ops={d} wipes={d} seed={d} blocks={d} compact_after={d} payload_bytes={d} cache_bytes={?d} async_compaction={}\n", .{
        mode, options.ops, options.wipes, options.seed, options.blocks, options.compact_after, options.payload_bytes, options.cache_bytes, options.async_compaction,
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
    print("S3 prefix {s}/{s}/ keep_objects={}\n", .{ namespace.bucket, prefix, options.keep and !options.probe_s3 });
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

test "the drill recovers indexed rows with deterministic payloads after each wipe" {
    const testing = std.testing;
    const options = try Options.parse(&.{ "--payload-bytes", "4096", "--ops", "9", "--wipes", "3", "--compact-after", "3" });
    try testing.expectEqual(4096, options.payload_bytes);

    var mock = mf.MockRemoteStore.init(testing.allocator, testing.io);
    defer mock.deinit();
    try execute(testing.allocator, mock.store(), options);
    try testing.expectEqual(0, mock.count());
}

test "the S3 probe checks signed conditional writes and deletion on loopback" {
    const testing = std.testing;
    try testing.expectError(error.MissingEndpoint, Options.parse(&.{"--probe-s3"}));

    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    var server: mf.R2.TestServer = undefined;
    var s3 = try server.start(memory.allocator());
    defer server.listener.deinit(testing.io);
    defer server.stop();
    defer s3.deinit();

    const endpoint = try memory.allocator().dupeSentinel(u8, s3.endpoint, 0);
    const options = try Options.parse(&.{
        "--probe-s3", "--s3-endpoint", endpoint, "--bucket", "test-bucket", "--prefix", "lab/drill",
    });
    try execute(testing.allocator, s3.remoteStore(), options);

    server.stop();
    if (server.failure) |err| return err;
    try testing.expectEqual(4, s3.stats.puts);
    try testing.expectEqual(2, s3.stats.gets);
    try testing.expectEqual(1, s3.stats.deletes);
    try testing.expectEqual(0, server.objects.count());
}

test "the S3 probe cleans up after an ambiguous PUT even with keep-objects" {
    const testing = std.testing;
    var mock = mf.MockRemoteStore.init(testing.allocator, testing.io);
    defer mock.deinit();
    mock.inject(.drop_put_reply_after_commit, "head");

    const options = Options{ .probe_s3 = true, .keep = true };
    try testing.expectError(error.OutcomeUnknown, execute(testing.allocator, mock.store(), options));
    try testing.expectEqual(0, mock.count());
}
