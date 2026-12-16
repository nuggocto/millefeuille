const std = @import("std");
const mf = @import("millefeuille");
const DrillStore = @import("drill_store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Block = mf.types.Block;
const testing = std.testing;

const usage =
    \\millefeuille-bench [--suite all|local|remote] [--json] [--help]
    \\  --dir PATH       Existing parent for private scratch (default /tmp)
    \\  --ops N          Local operations per workload (default 2000, FUA capped at 256)
    \\  --recovery-snapshots N  Snapshots retained during local recovery (0-16, default 0)
    \\  --remote-ops N   Flushes per level (default 64, at least one per worker)
    \\  --workers LIST   Concurrent writers (default 1,4,8,16)
    \\  --delay-ms N     Mock delay per request (default 10)
    \\  --s3-endpoint URL --bucket B --prefix P [--timeout-ms N]
    \\Live S3 uses R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY, plus optional
    \\R2_SESSION_TOKEN and R2_REGION. Each level deletes its own temporary objects.
    \\
;

const remote_blocks = 1024;
const geometry: mf.Lab.Geometry = .{
    .volume_id = @splat(0xb1),
    .block_count = 16384,
    .segment_max_bytes = 1024 * 1024,
};

const Options = struct {
    const Suite = enum { all, local, remote };

    suite: Suite = .all,
    dir: []const u8 = "/tmp",
    ops: u32 = 2000,
    recovery_snapshots: usize = 0,
    remote_ops: u32 = 64,
    workers: []const usize = &.{ 1, 4, 8, 16 },
    delay_ms: u32 = 10,
    endpoint: ?[]const u8 = null,
    bucket: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    json: bool = false,

    fn parse(arena: Allocator, args: []const [:0]const u8) !Options {
        const eql = std.mem.eql;
        const number = std.fmt.parseInt;
        var options: Options = .{};
        var explicit_delay = false;

        var i: usize = 0;
        while (i < args.len) {
            const key = args[i];
            i += 1;
            if (eql(u8, key, "--json")) {
                options.json = true;
                continue;
            }

            if (i == args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--"))
                return error.MissingValue;
            const value = args[i];
            i += 1;

            if (eql(u8, key, "--suite")) {
                options.suite = std.meta.stringToEnum(Suite, value) orelse return error.InvalidSuite;
            } else if (eql(u8, key, "--dir")) {
                options.dir = value;
            } else if (eql(u8, key, "--ops")) {
                options.ops = try number(u32, value, 10);
            } else if (eql(u8, key, "--recovery-snapshots")) {
                options.recovery_snapshots = try number(usize, value, 10);
                if (options.recovery_snapshots > mf.types.max_snapshots) return error.InvalidSnapshotCount;
            } else if (eql(u8, key, "--remote-ops")) {
                options.remote_ops = try number(u32, value, 10);
            } else if (eql(u8, key, "--workers")) {
                var levels: std.ArrayList(usize) = .empty;
                var parts = std.mem.splitScalar(u8, value, ',');
                while (parts.next()) |part| {
                    const count = try number(usize, part, 10);
                    if (count == 0 or count > remote_blocks) return error.InvalidWorkerCount;
                    try levels.append(arena, count);
                }
                options.workers = levels.items;
            } else if (eql(u8, key, "--delay-ms")) {
                options.delay_ms = try number(u32, value, 10);
                explicit_delay = true;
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

        if (options.ops == 0 or options.remote_ops == 0) return error.InvalidOperationCount;
        if (options.endpoint != null) {
            if (options.suite == .local or options.bucket == null or options.prefix == null or
                options.timeout_ms == 0 or (explicit_delay and options.delay_ms != 0)) return error.InvalidS3Options;
            options.delay_ms = 0;
        } else if (options.bucket != null or options.prefix != null or options.timeout_ms != null)
            return error.MissingEndpoint;

        return options;
    }
};

fn elapsed(io: Io, start: Io.Timestamp) u64 {
    return @intCast(start.durationTo(.now(io, .awake)).toNanoseconds());
}

fn ratio(n: u64, d: u64) f64 {
    return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
}

fn perSecond(count: usize, ns: u64) f64 {
    return ratio(count, @max(1, ns)) * std.time.ns_per_s;
}

const Latency = struct {
    p50: f64,
    p95: f64,
    p99: f64,
    max: f64,

    fn microseconds(ns: []u64) Latency {
        std.mem.sort(u64, ns, {}, std.sort.asc(u64));
        const last = ns.len - 1;

        return .{
            .p50 = ratio(ns[last / 2], 1000),
            .p95 = ratio(ns[last - ns.len / 20], 1000),
            .p99 = ratio(ns[last - ns.len / 100], 1000),
            .max = ratio(ns[last], 1000),
        };
    }
};

const TimedOps = struct {
    ops: usize,
    iops: f64,
    mib_per_s: f64,
    latency_us: Latency,

    fn measure(samples: []u64, ns: u64) TimedOps {
        const iops = perSecond(samples.len, ns);
        return .{
            .ops = samples.len,
            .iops = iops,
            .mib_per_s = iops * @sizeOf(Block) / (1024 * 1024),
            .latency_us = .microseconds(samples),
        };
    }
};

const LocalResult = struct {
    sequential_write: struct { ops: usize, iops: f64, mib_per_s: f64, flush_us: f64 },
    sequential_read: TimedOps,
    random_read: TimedOps,
    random_fua: TimedOps,
    amplification: struct {
        live_logical_bytes: u64,
        logical_bytes_written: u64,
        physical_bytes: u64,
        write_amp: f64,
        used_bytes_before: u64,
        space_amp_before: f64,
        compaction_us: f64,
        used_bytes_after: u64,
        space_amp_after: f64,
    },
    snapshot: struct {
        create_us: f64,
        first_write_us: Latency,
        read_ops: usize,
        read_iops: f64,
        delete_gc_us: f64,
        reclaimed_bytes: u64,
    },
    recovery: struct { snapshots: usize, checkpoint_us: f64, tail_ops: usize, tail_us: f64 },
};

const name_prefix = "millefeuille-bench-";
const Name = [name_prefix.len + 24]u8;

fn randomName(io: Io) !Name {
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    return name_prefix.* ++ std.fmt.bytesToHex(nonce, .lower);
}

const Scratch = struct {
    const marker = "bench-scratch.mf";

    parent: Io.Dir,
    dir: Io.Dir,
    name: Name,

    fn create(io: Io, parent: Io.Dir) !Scratch {
        const name = try randomName(io);
        try parent.createDir(io, &name, .fromMode(0o700));
        errdefer parent.deleteDir(io, &name) catch {};

        const dir = try parent.openDir(io, &name, .{ .follow_symlinks = false });
        errdefer dir.close(io);

        const file = try dir.createFile(io, marker, .{ .exclusive = true });
        defer file.close(io);
        errdefer dir.deleteFile(io, marker) catch {};
        try file.writeStreamingAll(io, &name);

        return .{ .parent = parent, .dir = dir, .name = name };
    }

    fn storage(self: *const Scratch, io: Io, name: []const u8) !mf.PosixStorage {
        try self.dir.createDir(io, name, .fromMode(0o700));
        return .{ .dir = try self.dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) };
    }

    fn cleanup(self: *const Scratch, io: Io) !void {
        var buf: [@sizeOf(Name) + 1]u8 = undefined;
        const contents = try self.dir.readFile(io, marker, &buf);
        if (!std.mem.eql(u8, contents, &self.name)) return error.InvalidScratchMarker;

        try self.dir.deleteTree(io, "workload");
        try self.dir.deleteTree(io, "amplification");
        try self.dir.deleteTree(io, "snapshot");
        try self.dir.deleteFile(io, marker);
        try self.parent.deleteDir(io, &self.name);
    }
};

fn measureOps(io: Io, volume: *mf.Volume, samples: []u64, ops: usize, mode: enum { sequential, random, fua }) !TimedOps {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    const working_set = @min(geometry.block_count, ops);
    var block: Block = @splat(0xfa);

    const start = Io.Timestamp.now(io, .awake);
    for (samples, 0..) |*latency, i| {
        const id: mf.types.BlockId = .{ .value = if (mode == .sequential)
            i % working_set
        else
            random.uintLessThan(usize, working_set) };

        const before = Io.Timestamp.now(io, .awake);
        if (mode == .fua) {
            _ = try volume.fuaWrite(id, &block);
        } else {
            try volume.read(id, &block);
        }
        latency.* = elapsed(io, before);
    }
    return TimedOps.measure(samples, elapsed(io, start));
}

fn checkDigest(volume: *mf.Volume, expected: [32]u8) !void {
    if (!std.mem.eql(u8, &expected, &try volume.logicalDigest())) return error.RecoveryMismatch;
}

fn checkRecovery(volume: *mf.Volume, digest: [32]u8, snapshots: usize) !void {
    try checkDigest(volume, digest);
    if (volume.snapshotCount() != snapshots) return error.SnapshotMismatch;

    for (0..snapshots) |i| {
        var data: Block = undefined;
        try volume.readSnapshot(.{ .value = i + 1 }, .{ .value = i * mf.CowMap.page_blocks }, &data);
        if (!std.mem.allEqual(u8, &data, @intCast(i + 1))) return error.SnapshotMismatch;
    }
}

fn workload(allocator: Allocator, io: Io, storage: mf.Storage, options: Options, result: *LocalResult) !void {
    const ops = options.ops;
    const samples = try allocator.alloc(u64, ops);
    defer allocator.free(samples);
    const block: Block = @splat(0x71);
    var digest: [32]u8 = undefined;

    const volume = try mf.Volume.init(allocator, storage, geometry);
    {
        errdefer volume.close() catch {};

        const start = Io.Timestamp.now(io, .awake);
        for (0..ops) |i| _ = try volume.write(.{ .value = i % geometry.block_count }, &block);

        const flush = Io.Timestamp.now(io, .awake);
        _ = try volume.flush();
        const flush_ns = elapsed(io, flush);
        const iops = perSecond(ops, elapsed(io, start));
        result.sequential_write = .{
            .ops = ops,
            .iops = iops,
            .mib_per_s = iops * @sizeOf(Block) / (1024 * 1024),
            .flush_us = ratio(flush_ns, 1000),
        };

        result.sequential_read = try measureOps(io, volume, samples, ops, .sequential);
        result.random_read = try measureOps(io, volume, samples, ops, .random);
        result.random_fua = try measureOps(io, volume, samples[0..@min(ops, 256)], ops, .fua);

        _ = try volume.checkpoint();
        for (0..options.recovery_snapshots) |i| {
            const changed: Block = @splat(@intCast(i + 1));
            _ = try volume.write(.{ .value = i * mf.CowMap.page_blocks }, &changed);
            _ = try volume.createSnapshot();
        }
        result.recovery.snapshots = options.recovery_snapshots;
        digest = try volume.logicalDigest();
    }
    try volume.close();

    const tail_ops = @max(ops, 512);
    const clean_start = Io.Timestamp.now(io, .awake);
    const clean = try mf.Volume.open(allocator, storage);
    {
        errdefer clean.close() catch {};
        result.recovery.checkpoint_us = ratio(elapsed(io, clean_start), 1000);
        try checkRecovery(clean, digest, options.recovery_snapshots);

        const tail_block: Block = @splat(0xbb);
        for (0..tail_ops) |i| _ = try clean.write(.{ .value = i % geometry.block_count }, &tail_block);
        _ = try clean.flush();
        digest = try clean.logicalDigest();
        result.recovery.tail_ops = tail_ops;
    }
    try clean.close();

    const tail_start = Io.Timestamp.now(io, .awake);
    const recovered = try mf.Volume.open(allocator, storage);
    result.recovery.tail_us = ratio(elapsed(io, tail_start), 1000);
    const verified = checkRecovery(recovered, digest, options.recovery_snapshots);
    try recovered.close();
    try verified;
}

fn amplification(allocator: Allocator, io: Io, volume: *mf.Volume, ops: usize, result: *LocalResult) !void {
    const hot = 256;
    const writes = @max(ops, 4 * hot);
    var block: Block = @splat(0);

    const passes = writes - hot / 2;
    for (0..passes) |i| {
        std.mem.writeInt(u64, block[0..8], i, .little);
        _ = try volume.write(.{ .value = i % hot }, &block);
    }
    _ = try volume.checkpoint();

    for (0..hot / 2) |i| {
        std.mem.writeInt(u64, block[0..8], passes + i, .little);
        _ = try volume.write(.{ .value = 2 * i }, &block);
    }
    _ = try volume.flush();

    const before = (try volume.capacityStatus()).used_bytes;
    const live = volume.map.memoryStats().live_blocks * @sizeOf(Block);
    const logical = writes * @sizeOf(Block);
    const digest = try volume.logicalDigest();

    const start = Io.Timestamp.now(io, .awake);
    if (!try volume.beginCompaction(null)) return error.NoCompactionCandidate;
    while (true) {
        while (try volume.stepCompaction() != .finished) {}
        if (!try volume.beginCompaction(null)) break;
    }
    const gc = try volume.collectGarbage(allocator);
    const duration = elapsed(io, start);
    try checkDigest(volume, digest);

    const after = (try volume.capacityStatus()).used_bytes;
    const physical = after + gc.reclaimed_bytes;
    result.amplification = .{
        .live_logical_bytes = live,
        .logical_bytes_written = logical,
        .physical_bytes = physical,
        .write_amp = ratio(physical, logical),
        .used_bytes_before = before,
        .space_amp_before = ratio(before, live),
        .compaction_us = ratio(duration, 1000),
        .used_bytes_after = after,
        .space_amp_after = ratio(after, live),
    };
}

fn snapshot(allocator: Allocator, io: Io, volume: *mf.Volume, ops: usize, result: *LocalResult) !void {
    const page_blocks = mf.CowMap.page_blocks;
    const pages = geometry.block_count / page_blocks;
    const original: Block = @splat(0x71);
    const changed: Block = @splat(0xa2);

    for (0..pages) |i| _ = try volume.write(.{ .value = i * page_blocks }, &original);
    _ = try volume.flush();

    const create_start = Io.Timestamp.now(io, .awake);
    const id = try volume.createSnapshot();
    const create_ns = elapsed(io, create_start);

    var samples: [pages]u64 = undefined;
    for (&samples, 0..) |*latency, i| {
        const start = Io.Timestamp.now(io, .awake);
        _ = try volume.write(.{ .value = i * page_blocks }, &changed);
        latency.* = elapsed(io, start);
    }
    _ = try volume.flush();

    var block: Block = undefined;
    const read_start = Io.Timestamp.now(io, .awake);
    for (0..ops) |i| {
        try volume.readSnapshot(id, .{ .value = i % pages * page_blocks }, &block);
        if (!std.mem.eql(u8, &block, &original)) return error.SnapshotMismatch;
    }
    const read_ns = elapsed(io, read_start);

    const before = (try volume.capacityStatus()).used_bytes;
    const delete_start = Io.Timestamp.now(io, .awake);
    try volume.deleteSnapshot(id);
    _ = try volume.collectGarbage(allocator);
    const delete_ns = elapsed(io, delete_start);
    const after = (try volume.capacityStatus()).used_bytes;

    result.snapshot = .{
        .create_us = ratio(create_ns, 1000),
        .first_write_us = .microseconds(&samples),
        .read_ops = ops,
        .read_iops = perSecond(ops, read_ns),
        .delete_gc_us = ratio(delete_ns, 1000),
        .reclaimed_bytes = before -| after,
    };
}

fn runLocal(allocator: Allocator, io: Io, scratch: *const Scratch, options: Options) !LocalResult {
    var result: LocalResult = undefined;
    var main_disk = try scratch.storage(io, "workload");
    defer main_disk.dir.close(io);
    try workload(allocator, io, main_disk.storage(), options, &result);

    var hot_disk = try scratch.storage(io, "amplification");
    defer hot_disk.dir.close(io);
    const hot = try mf.Volume.init(allocator, hot_disk.storage(), geometry);
    const measured = amplification(allocator, io, hot, options.ops, &result);
    try hot.close();
    try measured;

    var snapshot_disk = try scratch.storage(io, "snapshot");
    defer snapshot_disk.dir.close(io);
    const shared = try mf.Volume.init(allocator, snapshot_disk.storage(), geometry);
    const cost = snapshot(allocator, io, shared, options.ops, &result);
    try shared.close();
    try cost;

    return result;
}

fn local(allocator: Allocator, io: Io, options: Options) !LocalResult {
    const parent = try Io.Dir.cwd().openDir(io, options.dir, .{});
    defer parent.close(io);
    const scratch = try Scratch.create(io, parent);
    defer scratch.dir.close(io);

    const result = runLocal(allocator, io, &scratch, options);
    try scratch.cleanup(io);
    return result;
}

const RemoteResult = struct {
    workers: usize,
    delay_ms: ?u32,
    total_flushes: usize,
    wall_us: f64,
    flushes_per_s: f64,
    latency_us: Latency,
    batches: u64,
    batch_ratio: f64,
    puts: u64,
    gets: u64,
    deletes: u64,
    puts_per_flush: f64,
    bytes_uploaded: u64,
    verified_blocks: usize,
};

const Worker = struct {
    volume: *mf.Remote,
    index: usize,
    stride: usize,
    samples: []u64,
    start: *Io.Event,
    ready: Io.Event = .unset,
    failure: ?anyerror = null,

    fn slots(self: *const Worker) usize {
        return 1 + (remote_blocks - 1 - self.index) / self.stride;
    }

    fn blockId(self: *const Worker, i: usize) usize {
        return self.index + i % self.slots() * self.stride;
    }

    fn payload(self: *const Worker, i: usize) Block {
        var block: Block = @splat(@truncate(i + self.index + 1));
        std.mem.writeInt(u64, block[0..8], self.index, .little);
        std.mem.writeInt(u64, block[8..16], i, .little);
        return block;
    }

    fn run(self: *Worker) void {
        const io = self.volume.store.io;
        self.ready.set(io);
        self.start.waitUncancelable(io);
        self.writeAndFlush(io) catch |err| {
            self.failure = err;
        };
    }

    fn writeAndFlush(self: *Worker, io: Io) !void {
        for (self.samples, 0..) |*latency, i| {
            const sequence = try self.volume.write(self.blockId(i), &self.payload(i));
            const before = Io.Timestamp.now(io, .awake);
            const durable = try self.volume.flush();
            latency.* = elapsed(io, before);
            if (durable < sequence) return error.PrematureAck;
        }
    }

    fn verify(self: *const Worker, recovered: *mf.Remote) !usize {
        const n = self.samples.len;
        const first = n -| self.slots();
        for (first..n) |i| {
            var block: Block = undefined;
            try recovered.read(self.blockId(i), &block);
            if (!std.mem.eql(u8, &block, &self.payload(i))) return error.RecoveryMismatch;
        }
        return n - first;
    }
};

fn concurrentFlushes(allocator: Allocator, volume: *mf.Remote, workers: []Worker, samples: []u64) !u64 {
    const io = volume.store.io;
    const threads = try allocator.alloc(std.Thread, workers.len);
    defer allocator.free(threads);
    var gate: Io.Event = .unset;
    var offset: usize = 0;
    var started: usize = 0;
    var start: Io.Timestamp = undefined;

    {
        defer for (threads[0..started]) |thread| thread.join();
        errdefer {
            for (workers[0..started]) |*worker| worker.samples = &.{};
            gate.set(io);
        }

        for (workers, 0..) |*worker, index| {
            const n = samples.len / workers.len + @as(usize, @intFromBool(index < samples.len % workers.len));
            worker.* = .{
                .volume = volume,
                .index = index,
                .stride = workers.len,
                .samples = samples[offset..][0..n],
                .start = &gate,
            };
            offset += n;
            threads[index] = try std.Thread.spawn(.{}, Worker.run, .{worker});
            started += 1;
        }

        for (workers) |*worker| worker.ready.waitUncancelable(io);
        start = .now(io, .awake);
        gate.set(io);
    }

    const ns = elapsed(io, start);
    for (workers) |worker| {
        if (worker.failure) |err| return err;
    }
    return ns;
}

fn groupCommit(
    allocator: Allocator,
    store: mf.RemoteStore,
    counters: anytype,
    options: Options,
    count: usize,
) !RemoteResult {
    const total = @max(options.remote_ops, count);
    const samples = try allocator.alloc(u64, total);
    defer allocator.free(samples);
    const workers = try allocator.alloc(Worker, count);
    defer allocator.free(workers);

    var config: mf.Remote.Config = .{
        .volume_id = 1,
        .block_count = remote_blocks,
        .owner_id = 1,
        .compact_after_deltas = 32,
        .async_compaction = true,
    };

    const volume = try mf.Remote.create(allocator, store, config);
    const before = counters.*;
    const duration = concurrentFlushes(allocator, volume, workers, samples);
    const batches = volume.stats.batches;
    volume.abandon();
    const ns = try duration;
    const after = counters.*;

    config.owner_id += 1;
    const recovered = try mf.Remote.takeover(allocator, store, config);
    defer recovered.abandon();
    var verified: usize = 0;
    for (workers) |*worker| verified += try worker.verify(recovered);

    const puts = after.puts - before.puts;
    return .{
        .workers = count,
        .delay_ms = if (options.endpoint == null) options.delay_ms else null,
        .total_flushes = total,
        .wall_us = ratio(ns, 1000),
        .flushes_per_s = perSecond(total, ns),
        .latency_us = .microseconds(samples),
        .batches = batches,
        .batch_ratio = ratio(total, batches),
        .puts = puts,
        .gets = after.gets - before.gets,
        .deletes = after.deletes - before.deletes,
        .puts_per_flush = ratio(puts, total),
        .bytes_uploaded = after.bytes_uploaded - before.bytes_uploaded,
        .verified_blocks = verified,
    };
}

fn remoteLevel(
    allocator: Allocator,
    inner: mf.RemoteStore,
    counters: anytype,
    options: Options,
    count: usize,
) !RemoteResult {
    var tracked = DrillStore{ .inner = inner, .allocator = allocator, .delay_ms = options.delay_ms };
    const result = groupCommit(allocator, tracked.store(), counters, options, count);
    try tracked.finish(false);
    return result;
}

fn remote(allocator: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options, count: usize) !RemoteResult {
    const endpoint = options.endpoint orelse {
        var mock = mf.MockRemoteStore.init(allocator, io);
        defer mock.deinit();
        return remoteLevel(allocator, mock.store(), &mock.counters, options, count);
    };

    const namespace = try mf.R2.Namespace.init(options.bucket.?, options.prefix.?);
    const name = try randomName(io);
    const prefix = try std.mem.concat(allocator, u8, &.{ namespace.prefix, "/", &name });
    defer allocator.free(prefix);

    var backend = try mf.R2.S3Store.init(.{
        .allocator = allocator,
        .io = io,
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
    errdefer std.debug.print("S3 benchmark prefix {s}/{s}/\n", .{ namespace.bucket, prefix });

    return remoteLevel(allocator, backend.remoteStore(), &backend.stats, options, count);
}

const Report = struct {
    local: ?LocalResult = null,
    remote: []const RemoteResult = &.{},

    fn write(self: Report, writer: *Io.Writer, json: bool) !void {
        if (json) {
            try std.json.Stringify.value(self, .{}, writer);
            return writer.writeByte('\n');
        }

        if (self.local) |result| {
            inline for (comptime std.meta.fieldNames(LocalResult)) |name| {
                try writeRow(writer, name, @field(result, name));
            }
        }
        for (self.remote) |level| try writeRow(writer, "remote", level);
    }

    fn writeRow(writer: *Io.Writer, label: []const u8, row: anytype) !void {
        try writer.writeAll(label);
        inline for (comptime std.meta.fieldNames(@TypeOf(row))) |name| {
            const value = @field(row, name);
            if (@TypeOf(value) == Latency) {
                try writer.print(" {s}(p50={d:.3} p95={d:.3} p99={d:.3} max={d:.3})", .{
                    name, value.p50, value.p95, value.p99, value.max,
                });
            } else if (@TypeOf(value) == ?u32) {
                if (value) |ms| try writer.print(" delay_ms={d}", .{ms}) else try writer.writeAll(" store=s3");
            } else if (@TypeOf(value) == f64) {
                try writer.print(" {s}={d:.3}", .{ name, value });
            } else {
                try writer.print(" {s}={d}", .{ name, value });
            }
        }
        try writer.writeByte('\n');
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help"))
        return Io.File.stdout().writeStreamingAll(init.io, usage);

    const options = Options.parse(arena, args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };

    var report: Report = .{};
    if (options.suite != .remote) report.local = try local(init.gpa, init.io, options);
    if (options.suite != .local) {
        const levels = try arena.alloc(RemoteResult, options.workers.len);
        for (options.workers, levels) |count, *level| {
            level.* = try remote(init.gpa, init.io, init.environ_map, options, count);
        }
        report.remote = levels;
    }

    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    try report.write(&stdout.interface, options.json);
    try stdout.interface.flush();
}

test "benchmark options validate operation counts, worker lists and S3 arguments" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const defaults = try Options.parse(arena, &.{});
    try testing.expectEqual(.all, defaults.suite);
    try testing.expectEqualSlices(usize, &.{ 1, 4, 8, 16 }, defaults.workers);
    try testing.expectEqual(10, defaults.delay_ms);

    const live = try Options.parse(arena, &.{
        "--suite", "remote", "--workers", "3,7", "--s3-endpoint", "endpoint", "--prefix", "run", "--bucket", "test", "--json",
    });
    try testing.expectEqualSlices(usize, &.{ 3, 7 }, live.workers);
    try testing.expect(live.json);
    try testing.expectEqual(0, live.delay_ms);

    try testing.expectError(error.InvalidOperationCount, Options.parse(arena, &.{ "--ops", "0" }));
    try testing.expectError(error.InvalidSnapshotCount, Options.parse(arena, &.{ "--recovery-snapshots", "17" }));
    try testing.expectError(error.InvalidWorkerCount, Options.parse(arena, &.{ "--workers", "1,0" }));
    try testing.expectError(error.InvalidWorkerCount, Options.parse(arena, &.{ "--workers", "1025" }));
    try testing.expectError(error.InvalidS3Options, Options.parse(arena, &.{ "--s3-endpoint", "endpoint" }));
    try testing.expectError(error.MissingEndpoint, Options.parse(arena, &.{ "--prefix", "run" }));
    try testing.expectError(error.InvalidSuite, Options.parse(arena, &.{ "--suite", "invalid" }));
}

test "scratch cleanup refuses a mismatched marker before touching volume data" {
    const io = testing.io;
    const tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);
    const scratch = try Scratch.create(io, tmp);
    defer scratch.dir.close(io);

    const disk = try scratch.storage(io, "workload");
    defer disk.dir.close(io);
    try disk.dir.writeFile(io, .{ .sub_path = "data", .data = "intact" });
    try scratch.dir.writeFile(io, .{ .sub_path = Scratch.marker, .data = "wrong" });
    try testing.expectError(error.InvalidScratchMarker, scratch.cleanup(io));

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("intact", try disk.dir.readFile(io, "data", &buf));
    try scratch.dir.writeFile(io, .{ .sub_path = Scratch.marker, .data = &scratch.name });
    try scratch.cleanup(io);
    try testing.expectError(error.FileNotFound, tmp.openDir(io, &scratch.name, .{}));
}

test "local and mock smoke run produces a complete JSON report and cleans up objects" {
    const allocator = testing.allocator;
    const io = testing.io;
    const options: Options = .{ .ops = 4, .recovery_snapshots = 2, .remote_ops = 7, .delay_ms = 0 };
    const disk = try local(allocator, io, options);
    try testing.expect(disk.amplification.used_bytes_after < disk.amplification.used_bytes_before);
    try testing.expect(disk.snapshot.reclaimed_bytes > 0);

    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const level = try remoteLevel(allocator, mock.store(), &mock.counters, options, 3);
    try testing.expectEqual(0, mock.count());

    const report: Report = .{ .local = disk, .remote = &.{level} };
    var json = Io.Writer.Allocating.init(allocator);
    defer json.deinit();
    try report.write(&json.writer, true);
    const parsed = try std.json.parseFromSlice(Report, allocator, json.written(), .{});
    defer parsed.deinit();

    try testing.expectEqual(4, parsed.value.local.?.random_read.ops);
    try testing.expectEqual(7, parsed.value.remote[0].total_flushes);
    try testing.expectEqual(7, parsed.value.remote[0].verified_blocks);
    try testing.expect(parsed.value.remote[0].batches > 0);
}

test "remote cleanup includes a head whose PUT reply was lost" {
    var mock = mf.MockRemoteStore.init(testing.allocator, testing.io);
    defer mock.deinit();
    mock.inject(.drop_put_reply_after_commit, "head");

    try testing.expectError(error.OutcomeUnknown, remoteLevel(
        testing.allocator,
        mock.store(),
        &mock.counters,
        .{ .delay_ms = 0 },
        1,
    ));
    try testing.expectEqual(0, mock.count());
}

test "signed S3 requests recover concurrent writes and delete the temporary objects" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    var server: mf.R2.TestServer = undefined;
    var s3 = try server.start(memory.allocator());
    defer server.listener.deinit(testing.io);
    defer server.stop();
    defer s3.deinit();

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("R2_ACCESS_KEY_ID", "test");
    try env.put("R2_SECRET_ACCESS_KEY", "secret");
    try env.put("R2_SESSION_TOKEN", "session");
    try env.put("R2_REGION", "auto");

    const level = try remote(testing.allocator, testing.io, &env, .{
        .endpoint = s3.endpoint,
        .bucket = "test-bucket",
        .prefix = "lab/drill",
        .remote_ops = 1,
        .delay_ms = 0,
        .timeout_ms = 5000,
    }, 2);
    server.stop();
    if (server.failure) |err| return err;
    try testing.expectEqual(2, level.verified_blocks);
    try testing.expectEqual(0, server.objects.count());
}
