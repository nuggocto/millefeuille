const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const Remote = @import("volume.zig");
const RemoteStore = @import("remote_store.zig");
const Mock = RemoteStore.MockRemoteStore;
const Format = @import("format.zig");
const BlockTree = @import("block_tree.zig");
const Reference = @import("../engine/reference.zig");
const R2 = @import("../backup/r2.zig");

const config = Remote.Config{ .volume_id = 19, .block_count = 16, .owner_id = 17 };
const a: Remote.Block = @splat('A');
const b: Remote.Block = @splat('B');

const SparseImage = std.AutoHashMapUnmanaged(u64, *const Remote.Block);

fn referenceDigest(gpa: std.mem.Allocator, block_count: u64, blocks: *const SparseImage) !Format.Digest {
    const pages = (block_count + 63) / 64;
    const root = try gpa.alloc(u8, 12 + pages * 32);
    defer gpa.free(root);
    @memcpy(root[0..4], "MFRT");
    std.mem.writeInt(u64, root[4..12], block_count, .little);

    const zero = Format.digest(&Format.zero);
    for (0..pages) |page| {
        var hash = std.crypto.hash.Blake3.init(.{});
        for (page * 64..@min((page + 1) * 64, block_count)) |id| {
            const leaf = if (blocks.get(id)) |block| Format.digest(block) else zero;
            hash.update(&leaf);
        }
        hash.final(root[12 + page * 32 ..][0..32]);
    }
    return Format.digest(root);
}

fn fromReference(model: *const Reference) !Format.Digest {
    var image: SparseImage = .empty;
    defer image.deinit(allocator);

    for (model.visible, 0..) |*block, id| try image.put(allocator, id, block);
    return referenceDigest(allocator, model.visible.len, &image);
}

fn expectBlock(volume: *Remote, id: u64, expected: *const Remote.Block) !void {
    var data: Remote.Block = undefined;
    try volume.read(id, &data);
    try testing.expectEqualSlices(u8, expected, &data);
}

test "remote flush, discard and close recover the same blocks as the reference model" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var model = try Reference.init(allocator, config.block_count);
    defer model.deinit();

    {
        const volume = try Remote.create(allocator, store, config);

        try testing.expectError(error.ObjectAlreadyExists, Remote.create(allocator, store, config));
        try testing.expectEqual(try model.write(5, &a), try volume.write(5, &a));
        try expectBlock(volume, 5, &a);
        try testing.expectEqual(model.flush(), try volume.flush());
        try testing.expectEqual(try model.write(4, &b), try volume.write(4, &b));
        try testing.expectEqual(try model.discard(5), try volume.discard(5));
        try testing.expectEqual(try fromReference(&model), volume.logicalDigest());
        try volume.close();
    }

    const fresh = try Remote.open(allocator, store, config);
    defer fresh.abandon();

    try testing.expectEqual(3, fresh.durable_seq);
    try testing.expectEqual(try fromReference(&model), fresh.logicalDigest());
    try expectBlock(fresh, 4, &b);
    try expectBlock(fresh, 5, &Format.zero);
    try expectBlock(fresh, 0, &Format.zero);
}

test "small flush publishes only the head unless inline storage is disabled" {
    for ([_]bool{ true, false }) |allow_inline| {
        var mock = Mock.init(allocator, io);
        defer mock.deinit();
        var options = config;
        if (!allow_inline) options.max_inline_head_bytes = 0;

        const volume = try Remote.create(allocator, mock.store(), options);
        const before = mock.stats();
        try writeBatch(volume, 5, &a);
        const requests: u64 = if (allow_inline) 1 else 2;
        try testing.expectEqual(requests, mock.stats().puts - before.puts);
        try testing.expectEqual(0, mock.stats().gets);
        try testing.expectEqual(0, mock.stats().deletes);
        try testing.expectEqual(requests, mock.count());
        try volume.close();

        const fresh = try Remote.open(allocator, mock.store(), options);
        defer fresh.abandon();
        try testing.expectEqual(requests, mock.stats().gets);
        try testing.expectEqual(requests, fresh.stats.cold_start_gets);
        try testing.expectEqual(2, fresh.head.write_epoch);
        try testing.expectEqual(1, fresh.head.commit_epoch);
        try expectBlock(fresh, 5, &a);
    }
}

test "takeover replays a mixed chain and a background base frees its inline budget" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 2;
    const write_frame_bytes = 4163;
    options.max_inline_head_bytes = write_frame_bytes;
    options.cache_bytes = @sizeOf(Remote.Block);

    {
        const volume = try Remote.create(allocator, mock.store(), options);
        defer volume.abandon();
        try writeBatch(volume, 1, &a);
        try writeBatch(volume, 2, &b);
        try testing.expectEqual(4, mock.stats().puts);
        try testing.expectEqual(0, mock.stats().deletes);
    }

    {
        const volume = try Remote.takeover(allocator, mock.store(), options);
        defer volume.abandon();
        try testing.expectEqual(2, mock.stats().gets);
        try testing.expectEqual(2, volume.stats.cold_start_gets);
        try expectBlock(volume, 1, &a);
        try expectBlock(volume, 2, &b);

        _ = try volume.discard(1);
        _ = try volume.flush();
        try waitForBase(volume);
        try testing.expectEqual(4, mock.stats().gets);
        try testing.expectEqual(0, mock.stats().deletes);
        try testing.expectEqual(4, mock.count());

        const before = mock.stats();
        try writeBatch(volume, 3, &a);
        volume.waitForCleanup();
        try testing.expectEqual(1, mock.stats().puts - before.puts);
        try testing.expectEqual(2, mock.stats().deletes);
        try testing.expectEqual(2, mock.count());
    }

    const before = mock.stats();
    const fresh = try Remote.takeover(allocator, mock.store(), options);
    defer fresh.abandon();
    try testing.expectEqual(2, mock.stats().gets - before.gets);
    try testing.expectEqual(2, fresh.stats.cold_start_gets);
    try testing.expectEqual(4, fresh.durable_seq);
    try expectBlock(fresh, 1, &Format.zero);
    try expectBlock(fresh, 2, &b);
    try expectBlock(fresh, 3, &a);
}

test "remote mock changes opaque tags even on identical overwrites" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();

    const first = try store.putConditional(allocator, "key", "x", .if_absent);
    defer allocator.free(first);
    const second = try store.putConditional(allocator, "key", "x", .{ .if_match = first });
    defer allocator.free(second);

    try testing.expect(!std.mem.eql(u8, first, second));
    try testing.expectError(error.PreconditionFailed, store.putConditional(allocator, "key", "x", .{ .if_match = first }));
    try testing.expectError(error.ObjectAlreadyExists, store.putConditional(allocator, "key", "x", .if_absent));
    try testing.expectEqual(2, mock.stats().precondition_failures);
}

test "remote occupied head refuses open and takeover fences the previous epoch even with the same owner" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();

    const old = try Remote.create(allocator, store, config);
    _ = try old.write(1, &a);
    _ = try old.flush();
    try testing.expectError(error.HeadOccupied, Remote.open(allocator, store, config));

    const winner = try Remote.takeover(allocator, store, config);
    defer winner.abandon();
    try testing.expectEqual(2, winner.head.write_epoch);
    try expectBlock(winner, 1, &a);

    _ = try old.write(1, &b);
    try testing.expectError(error.Fenced, old.flush());
    try testing.expectError(error.Fenced, old.write(2, &b));
    try testing.expectError(error.Fenced, old.discard(1));
    try testing.expectError(error.Fenced, old.flush());
    const puts = mock.stats().puts;
    try old.close();
    try testing.expectEqual(puts, mock.stats().puts);
    try expectBlock(winner, 1, &a);
}

test "remote lost inline head reply after publication needs only one readback" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();

    {
        const volume = try Remote.create(allocator, store, config);
        defer volume.abandon();
        _ = try volume.write(1, &a);
        mock.inject(.drop_put_reply_after_commit, "head");

        try testing.expectEqual(1, try volume.flush());
        try testing.expectEqual(1, volume.stats.reconciliations);
        try testing.expectEqual(2, mock.stats().puts);
        try testing.expectEqual(1, mock.stats().gets);
        try testing.expectEqual(0, mock.stats().deletes);

        _ = try volume.write(2, &b);
        try testing.expectEqual(2, try volume.flush());
    }

    const fresh = try Remote.takeover(allocator, store, config);
    defer fresh.abandon();
    try expectBlock(fresh, 1, &a);
    try expectBlock(fresh, 2, &b);
}

test "remote lost head reply before publication preserves the prior frontier and closes admission" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    const volume = try Remote.create(allocator, store, config);
    _ = try volume.write(1, &a);
    _ = try volume.flush();

    _ = try volume.write(1, &b);
    mock.inject(.drop_put_reply_before_commit, "head");
    try testing.expectError(error.OutcomeUnknown, volume.flush());
    try testing.expectEqual(1, volume.durable_seq);
    try testing.expectError(error.RecoveryRequired, volume.flush());
    try testing.expectError(error.RecoveryRequired, volume.write(1, &b));
    try testing.expectError(error.RecoveryRequired, volume.discard(1));
    try volume.close();
    try testing.expectEqual(3, mock.stats().puts);
    try testing.expectEqual(1, mock.stats().gets);
    try testing.expectEqual(0, mock.stats().deletes);
    try testing.expectError(error.HeadOccupied, Remote.open(allocator, store, config));

    const fresh = try Remote.takeover(allocator, store, config);
    defer fresh.abandon();
    try testing.expectEqual(1, fresh.durable_seq);
    try expectBlock(fresh, 1, &a);
}

test "a lost reply to the vacant head update preserves inline data and allows normal open" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const volume = try Remote.create(allocator, mock.store(), config);
    try writeBatch(volume, 1, &a);
    mock.inject(.drop_put_reply_after_commit, "head");
    try volume.close();
    try testing.expectEqual(1, mock.stats().gets);

    const fresh = try Remote.open(allocator, mock.store(), config);
    defer fresh.abandon();
    try expectBlock(fresh, 1, &a);
}

const Competitor = struct {
    store: RemoteStore,

    fn claim(ctx: *anyopaque) !void {
        const self: *Competitor = @ptrCast(@alignCast(ctx));
        var options = config;
        options.owner_id += 1;

        const winner = try Remote.takeover(allocator, self.store, options);
        defer winner.abandon();
        _ = try winner.write(1, &b);
        _ = try winner.flush();
    }
};

test "remote takeover immediately before head CAS preserves the winning commit" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    const volume = try Remote.create(allocator, store, config);
    defer volume.abandon();

    var competitor = Competitor{ .store = store };
    mock.beforeHeadCas(.{ .context = &competitor, .run = Competitor.claim });
    _ = try volume.write(1, &a);
    try testing.expectError(error.Fenced, volume.flush());
    try testing.expectEqual(1, mock.stats().precondition_failures);

    const fresh = try Remote.takeover(allocator, store, config);
    defer fresh.abandon();
    try expectBlock(fresh, 1, &b);
}

const Gate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    const timeout = std.Io.Timeout{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

    fn pause(ctx: *anyopaque) !void {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        self.entered.set(io);
        try self.release.waitTimeout(io, timeout);
    }
};

const Writer = struct {
    volume: *Remote,
    id: u64,
    accepted: std.Io.Event = .unset,
    failure: ?anyerror = null,

    fn run(self: *Writer) void {
        self.writeAndFlush() catch |err| {
            self.failure = err;
            self.accepted.set(io);
        };
    }

    fn writeAndFlush(self: *Writer) !void {
        const block: Remote.Block = @splat(@intCast(self.id + 1));
        const seq = try self.volume.write(self.id, &block);
        self.accepted.set(io);
        if (try self.volume.flush() < seq) return error.PrematureAck;
    }
};

test "remote concurrent flushes share one next batch and recover every acknowledged block" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var options = config;
    options.max_unacked_bytes = 8 * @sizeOf(Remote.Block);

    {
        const volume = try Remote.create(allocator, store, options);
        defer volume.abandon();
        var gate: Gate = .{};
        mock.beforeHeadCas(.{ .context = &gate, .run = Gate.pause });

        var writers: [8]Writer = undefined;
        var threads: [8]std.Thread = undefined;
        {
            var started: usize = 0;
            defer for (threads[0..started]) |thread| thread.join();
            defer gate.release.set(io);

            for (&writers, 0..) |*writer, i| {
                writer.* = .{ .volume = volume, .id = i };
                threads[i] = try std.Thread.spawn(.{}, Writer.run, .{writer});
                started += 1;
                if (i == 0) try gate.entered.waitTimeout(io, Gate.timeout);
            }
            for (&writers) |*writer| try writer.accepted.waitTimeout(io, Gate.timeout);
            try testing.expectError(error.UnackedLimitExceeded, volume.discard(0));
        }

        for (&writers) |*writer| {
            if (writer.failure) |err| return err;
        }
        try testing.expectEqual(8, volume.stats.flushes);
        try testing.expectEqual(2, volume.stats.batches);
        try testing.expectEqual(3, mock.stats().puts);
        try testing.expectEqual(0, mock.stats().deletes);
    }

    const fresh = try Remote.takeover(allocator, store, options);
    defer fresh.abandon();
    try testing.expectEqual(8, fresh.durable_seq);
    for (0..8) |i| {
        const block: Remote.Block = @splat(@intCast(i + 1));
        try expectBlock(fresh, i, &block);
    }
}

test "remote periodic compaction keeps cold reads bounded and removes superseded objects" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var options = config;
    options.compact_after_deltas = 3;
    options.max_inline_head_bytes = 0;
    options.async_compaction = false;

    {
        const volume = try Remote.create(allocator, store, options);
        defer volume.abandon();
        for (0..7) |i| {
            if (i == 3) {
                _ = try volume.discard(0);
            } else {
                _ = try volume.write(i, &a);
            }
            _ = try volume.flush();
        }
        try testing.expectEqual(2, volume.stats.compactions);
        try testing.expectEqual(3, mock.count());
        try testing.expectEqual(5, mock.stats().deletes);
    }

    const before = mock.stats().gets;
    const fresh = try Remote.takeover(allocator, store, options);
    defer fresh.abandon();

    try testing.expectEqual(mock.stats().gets - before, fresh.stats.cold_start_gets);
    try testing.expectEqual(3, fresh.stats.cold_start_gets);
    try expectBlock(fresh, 0, &Format.zero);
    try expectBlock(fresh, 2, &a);
    try expectBlock(fresh, 6, &a);
}

test "remote bounds and admission budget protect the visible and durable frontiers" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.max_unacked_bytes = @sizeOf(Remote.Block);

    const volume = try Remote.create(allocator, mock.store(), options);
    defer volume.abandon();

    var block: Remote.Block = undefined;
    try testing.expectError(error.OutOfBounds, volume.read(config.block_count, &block));
    try testing.expectError(error.OutOfBounds, volume.write(config.block_count, &a));
    try testing.expectError(error.OutOfBounds, volume.discard(config.block_count));
    _ = try volume.write(1, &b);
    try testing.expectError(error.UnackedLimitExceeded, volume.write(1, &a));
    try expectBlock(volume, 1, &b);
    try testing.expectEqual(1, try volume.flush());

    _ = try volume.discard(1);
    try expectBlock(volume, 1, &Format.zero);
    try testing.expectEqual(2, try volume.flush());
}

fn overwrite(store: RemoteStore, key: []const u8, data: []const u8) !void {
    const tag = try store.putConditional(allocator, key, data, .any);
    allocator.free(tag);
}

fn damage(store: RemoteStore, key: []const u8) !void {
    const object = try store.getWithEtag(allocator, key);
    defer object.deinit(allocator);

    object.data[object.data.len / 2] ^= 1;
    try overwrite(store, key, object.data);
}

fn overwriteHead(store: RemoteStore, head: *const Format.Head) !void {
    const data = try head.encode(allocator);
    defer allocator.free(data);
    try overwrite(store, "head", data);
}

test "remote cold recovery fails closed on damaged or missing objects and an inconsistent logical digest" {
    const Damage = enum { head, delta, base, missing_delta, missing_base, logical, epoch };
    for (std.enums.values(Damage)) |fault| {
        var mock = Mock.init(allocator, io);
        defer mock.deinit();
        const store = mock.store();
        var options = config;
        options.compact_after_deltas = 2;
        options.async_compaction = false;
        options.max_inline_head_bytes = 0;

        {
            const volume = try Remote.create(allocator, store, options);
            defer volume.abandon();
            for (0..3) |id| {
                _ = try volume.write(id, &a);
                _ = try volume.flush();
            }

            var head = volume.head;
            const base = head.base_ref.?.key.slice();
            const delta = head.deltas[0].payload.external.key.slice();
            switch (fault) {
                .head => try damage(store, "head"),
                .base => try damage(store, base),
                .delta => try damage(store, delta),
                .missing_base => try store.delete(base),
                .missing_delta => try store.delete(delta),
                .logical => {
                    head.logical_digest[0] ^= 1;
                    try overwriteHead(store, &head);
                },
                .epoch => {
                    head.write_epoch += 1;
                    head.commit_epoch = head.write_epoch;
                    try overwriteHead(store, &head);
                },
            }
        }
        try testing.expectError(error.Corrupt, Remote.takeover(allocator, store, options));
    }
}

fn updateCrc(data: []u8) void {
    const end = data.len - 4;
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(data[0..end]);
    std.mem.writeInt(u32, data[end..][0..4], crc, .little);
}

test "head rejects earlier versions and a commit epoch that disagrees with the final inline frame" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const volume = try Remote.create(allocator, mock.store(), config);
    defer volume.abandon();
    try writeBatch(volume, 1, &a);

    const data = try volume.head.encode(allocator);
    defer allocator.free(data);
    for ([_]u16{ 1, 2 }) |version| {
        std.mem.writeInt(u16, data[4..6], version, .little);
        updateCrc(data);
        try testing.expectError(error.Corrupt, Format.Head.decode(allocator, data));
    }

    var head = volume.head;
    head.write_epoch = 2;
    for ([_]u64{ 0, 2, 3 }) |epoch| {
        head.commit_epoch = epoch;
        try overwriteHead(mock.store(), &head);
        try testing.expectError(error.Corrupt, Remote.takeover(allocator, mock.store(), config));
    }
}

fn copyHead(gpa: std.mem.Allocator, bytes: []const u8) !void {
    const copy = blk: {
        const head = try Format.Head.decode(gpa, bytes);
        defer head.deinit(gpa);
        break :blk try head.clone(gpa);
    };
    defer copy.deinit(gpa);

    const encoded = try copy.encode(gpa);
    defer gpa.free(encoded);
    try testing.expectEqualSlices(u8, bytes, encoded);
}

test "decoded heads and compaction snapshots own their inline frames across allocation failures" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const volume = try Remote.create(allocator, mock.store(), config);
    defer volume.abandon();
    try writeBatch(volume, 0, &a);
    try writeBatch(volume, 1, &b);
    const bytes = try volume.head.encode(allocator);
    defer allocator.free(bytes);

    try testing.checkAllAllocationFailures(allocator, copyHead, .{bytes});
}

test "remote malformed frames fail even with a valid outer digest" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const volume = try Remote.create(allocator, mock.store(), config);
    defer volume.abandon();
    _ = try volume.write(0, &a);
    _ = try volume.discard(1);
    _ = try volume.flush();

    var head = volume.head;
    var delta = head.deltas[0];
    const original = delta.payload.inline_data;
    try testing.expect(original.len < 2 * a.len);
    head.deltas = (&delta)[0..1];

    var tree = try BlockTree.init(allocator, config.block_count, .{ .io = io });
    defer tree.deinit();

    const Fault = enum { magic, version, crc, bounds, order, op, trailing, truncated };
    for (std.enums.values(Fault)) |fault| {
        const bytes = try allocator.alloc(u8, original.len + 1);
        defer allocator.free(bytes);
        @memcpy(bytes[0..original.len], original);
        var data = bytes[0..original.len];
        const header_size = 6 + 5 * 8;
        const second = header_size + 17 + a.len;
        switch (fault) {
            .magic => data[0] ^= 1,
            .version => data[4] ^= 1,
            .crc => data[data.len - 1] ^= 1,
            .bounds => std.mem.writeInt(u64, data[header_size + 1 ..][0..8], config.block_count, .little),
            .order => std.mem.writeInt(u64, data[second + 9 ..][0..8], 1, .little),
            .op => data[second] = 3,
            .trailing => data = bytes,
            .truncated => data = data[0 .. data.len - 1],
        }
        if (fault != .crc) updateCrc(data);
        delta.payload = .{ .inline_data = data };
        const frame = try head.encode(allocator);
        defer allocator.free(frame);
        try testing.expectError(error.Corrupt, Format.Head.decode(allocator, frame));

        const hash = Format.digest(data);
        delta.payload = .{ .external = .{ .key = .delta(1, 2, hash), .digest = hash, .byte_len = data.len } };
        try testing.expectError(error.Corrupt, Format.applyDelta(data, &head, &delta, 0, &tree));
    }
}

test "remote lost reply with failed readback leaves the volume closed to new writes" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    const volume = try Remote.create(allocator, store, config);
    defer volume.abandon();

    const Drop = struct {
        fn run(ctx: *anyopaque) !void {
            const target: *Mock = @ptrCast(@alignCast(ctx));
            target.inject(.fail_next_get, "head");
            return error.OutcomeUnknown;
        }
    };
    mock.beforeHeadCas(.{ .context = &mock, .run = Drop.run });
    _ = try volume.write(0, &a);
    try testing.expectError(error.RequestTimeout, volume.flush());
    try testing.expectError(error.RecoveryRequired, volume.write(0, &b));
}

test "remote loopback S3 publishes and recovers with signed conditional headers" {
    const Server = @import("../backup/r2_test.zig").Mock;
    var memory = std.heap.ArenaAllocator.init(allocator);
    defer memory.deinit();
    var server: Server = undefined;
    var s3 = try server.start(memory.allocator());
    defer server.listener.deinit(io);
    defer server.stop();
    defer s3.deinit();

    s3.namespace = try R2.Namespace.init("test-bucket", "lab/drill/remote");
    s3.timeout_ms = 5000;
    const store = s3.remoteStore();
    const volume = try Remote.create(allocator, store, config);
    _ = try volume.write(3, &b);
    _ = try volume.flush();
    try testing.expectEqual(1, volume.stats.reconciliations);
    try volume.close();

    const fresh = try Remote.open(allocator, store, config);
    defer fresh.abandon();
    try expectBlock(fresh, 3, &b);
    try testing.expectEqual(1, fresh.durable_seq);

    server.stop();
    if (server.failure) |err| return err;
}

test "remote seeded wipes replay acknowledged prefixes across epochs and compactions" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var model = try Reference.init(allocator, config.block_count);
    defer model.deinit();

    var prng = std.Random.DefaultPrng.init(0x43ac_9801);
    const random = prng.random();
    var options = config;
    options.compact_after_deltas = 4;
    options.async_compaction = false;

    var volume = try Remote.create(allocator, store, options);
    for (0..24) |_| {
        for (0..1 + random.uintLessThan(usize, 8)) |_| {
            const id = random.uintLessThan(u64, options.block_count);
            if (random.uintLessThan(u8, 3) == 0) {
                try testing.expectEqual(try model.discard(id), try volume.discard(id));
            } else {
                const block: Remote.Block = @splat(random.int(u8));
                try testing.expectEqual(try model.write(id, &block), try volume.write(id, &block));
            }
        }

        switch (random.uintLessThan(u8, 4)) {
            0 => {},
            1 => {
                mock.inject(.drop_put_reply_before_commit, "head");
                try testing.expectError(error.OutcomeUnknown, volume.flush());
            },
            else => |mode| {
                if (mode == 2) mock.inject(.drop_put_reply_after_commit, "head");
                try testing.expectEqual(model.flush(), try volume.flush());
            },
        }

        volume.abandon();
        model.crash();
        options.owner_id += 1;
        volume = try Remote.takeover(allocator, store, options);
        try testing.expectEqual(model.durable_seq, volume.durable_seq);
        try testing.expectEqual(try fromReference(&model), volume.logicalDigest());
    }
    try volume.close();
}

test "remote sparse 64 MiB image matches a full tree after edits, compactions and cold replay" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.block_count = 16_384;
    options.compact_after_deltas = 1;
    options.async_compaction = false;

    var image: SparseImage = .empty;
    defer image.deinit(allocator);

    {
        const volume = try Remote.create(allocator, mock.store(), options);
        defer volume.abandon();
        try testing.expectEqual(0, volume.liveBlocks());
        try testing.expectEqual(try referenceDigest(allocator, options.block_count, &image), volume.logicalDigest());

        const Edit = struct { id: u64, data: ?*const Remote.Block, live: usize };
        const edits = [_]Edit{
            .{ .id = 16_383, .data = &b, .live = 1 },
            .{ .id = 64, .data = &a, .live = 2 },
            .{ .id = 63, .data = &b, .live = 3 },
            .{ .id = 64, .data = &b, .live = 3 },
            .{ .id = 63, .data = &Format.zero, .live = 2 },
            .{ .id = 65, .data = &a, .live = 3 },
            .{ .id = 64, .data = null, .live = 2 },
            .{ .id = 16_383, .data = &Format.zero, .live = 1 },
        };
        for (edits) |edit| {
            if (edit.data) |block| {
                _ = try volume.write(edit.id, block);
                try image.put(allocator, edit.id, block);
            } else {
                _ = try volume.discard(edit.id);
                _ = image.remove(edit.id);
            }

            try testing.expectEqual(edit.live, volume.liveBlocks());
            try expectBlock(volume, edit.id, edit.data orelse &Format.zero);
            _ = try volume.flush();
            const expected = try referenceDigest(allocator, options.block_count, &image);
            try testing.expectEqual(expected, volume.head.logical_digest);
            try testing.expectEqual(expected, volume.logicalDigest());
        }
        try testing.expectEqual(2, volume.stats.compactions);
    }

    var meter = testing.FailingAllocator.init(allocator, .{});
    const fresh = try Remote.takeover(meter.allocator(), mock.store(), options);
    defer fresh.abandon();

    try testing.expect(meter.allocated_bytes < options.block_count * @sizeOf(Remote.Block));
    try testing.expectEqual(2, fresh.stats.cold_start_gets);
    try testing.expectEqual(1, fresh.liveBlocks());
    try testing.expectEqual(try referenceDigest(allocator, options.block_count, &image), fresh.logicalDigest());
    try expectBlock(fresh, 64, &Format.zero);
    try expectBlock(fresh, 65, &a);
    try expectBlock(fresh, 16_383, &Format.zero);
}

test "the final page hashes exactly the remaining blocks when filled and cleared" {
    for (1..65) |tail| {
        const count = 64 + tail;
        var tree = try BlockTree.init(allocator, count, .{ .io = io });
        defer tree.deinit();
        var image: SparseImage = .empty;
        defer image.deinit(allocator);

        const empty = try referenceDigest(allocator, count, &image);
        try testing.expectEqual(empty, tree.logicalDigest());
        try tree.set(count - 1, &a);
        try image.put(allocator, count - 1, &a);
        try testing.expectEqual(try referenceDigest(allocator, count, &image), tree.logicalDigest());
        tree.clear(count - 1);
        try testing.expectEqual(empty, tree.logicalDigest());
    }
}

fn flushMixedBatches(gpa: std.mem.Allocator) !void {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.async_compaction = false;
    options.compact_after_deltas = 2;
    options.max_inline_head_bytes = 6 * 1024;
    const volume = try Remote.create(gpa, mock.store(), options);
    defer volume.abandon();

    _ = volume.write(1, &a) catch |err| {
        try testing.expectEqual(0, volume.accepted_seq);
        try testing.expectEqual(0, volume.liveBlocks());
        try testing.expectEqual(volume.head.logical_digest, volume.logicalDigest());
        try expectBlock(volume, 1, &Format.zero);
        return err;
    };

    try testing.expectEqual(1, try volume.flush());
    try writeBatch(volume, 2, &b);
    try writeBatch(volume, 3, &a);
}

test "allocation failures during sparse writes, mixed flushes and compaction leave no partial writes or leaks" {
    try testing.checkAllAllocationFailures(allocator, flushMixedBatches, .{});
}

test "bounded cache spills live blocks, preserves recency across base scans and recovers after a wipe" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.block_count = 64;
    options.cache_bytes = 4095;
    try testing.expectError(error.InvalidConfig, Remote.create(allocator, mock.store(), options));

    options.cache_bytes = 8 * 4096 + 1;
    options.async_compaction = false;
    options.compact_after_deltas = 2;
    options.max_inline_head_bytes = 0;
    var reference = try BlockTree.init(allocator, options.block_count, .{ .io = io });
    defer reference.deinit();

    {
        const volume = try Remote.create(allocator, mock.store(), options);
        defer volume.abandon();

        for (0..48) |id| {
            const data: Remote.Block = @splat(@intCast(id + 1));
            _ = try volume.write(id, &data);
            try reference.set(id, &data);
            try testing.expect(volume.residentBlocks() <= 8);
        }
        try testing.expectEqual(48, volume.liveBlocks());
        try testing.expectEqual(40, volume.stats.cache_evictions);
        try testing.expectEqual(reference.logicalDigest(), volume.logicalDigest());
        _ = try volume.flush();

        try expectBlock(volume, 40, &@as(Remote.Block, @splat(41)));
        _ = try volume.write(0, &b);
        try reference.set(0, &b);
        _ = try volume.flush();

        try expectBlock(volume, 40, &@as(Remote.Block, @splat(41)));
        try expectBlock(volume, 0, &b);
        try testing.expectEqual(3, volume.stats.cache_hits);
        try testing.expectEqual(0, volume.stats.cache_misses);
        try expectBlock(volume, 41, &@as(Remote.Block, @splat(42)));
        try testing.expectEqual(1, volume.stats.cache_misses);

        for (0..48) |id| {
            switch (id % 4) {
                0 => {
                    _ = try volume.discard(id);
                    reference.clear(id);
                },
                1 => {
                    _ = try volume.write(id, &Format.zero);
                    reference.clear(id);
                },
                2 => {
                    _ = try volume.write(id, &a);
                    try reference.set(id, &a);
                },
                else => {},
            }

            var expected: Remote.Block = undefined;
            try reference.read(id, &expected);
            try expectBlock(volume, id, &expected);
            try testing.expect(volume.residentBlocks() <= 8);
            try testing.expectEqual(reference.logicalDigest(), volume.logicalDigest());
        }
        _ = try volume.flush();
        try testing.expectEqual(24, volume.liveBlocks());
        try testing.expect(volume.stats.cache_misses > 1);
    }

    const fresh = try Remote.takeover(allocator, mock.store(), options);
    defer fresh.abandon();
    try testing.expectEqual(reference.logicalDigest(), fresh.logicalDigest());
    try testing.expectEqual(reference.liveCount(), fresh.liveBlocks());
    for (0..options.block_count) |id| {
        var expected: Remote.Block = undefined;
        try reference.read(id, &expected);
        try expectBlock(fresh, id, &expected);
        try testing.expect(fresh.residentBlocks() <= 8);
    }
}

fn waitForBase(volume: *Remote) !void {
    volume.mutex.lockUncancelable(io);
    defer volume.mutex.unlock(io);

    while (volume.compacting) try volume.changed.waitTimeout(io, &volume.mutex, Gate.timeout);
    if (volume.compaction_error) |err| return err;
    try testing.expect(volume.ready_base != null);
}

fn writeBatch(volume: *Remote, id: u64, data: *const Remote.Block) !void {
    const seq = try volume.write(id, data);
    try testing.expectEqual(seq, try volume.flush());
}

const CheckReferences = struct {
    store: RemoteStore,
    head: Format.Head,

    fn check(ctx: *anyopaque) !void {
        const self: *CheckReferences = @ptrCast(@alignCast(ctx));
        if (self.head.base_ref) |base| {
            const object = try self.store.getWithEtag(allocator, base.key.slice());
            object.deinit(allocator);
        }
        for (self.head.deltas) |delta| {
            if (delta.payload == .inline_data) continue;
            const object = try self.store.getWithEtag(allocator, delta.payload.external.key.slice());
            object.deinit(allocator);
        }
    }
};

test "background compaction preserves later deltas and reclaims only after publishing each base" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.cache_bytes = 4096;
    options.compact_after_deltas = 3;
    options.max_inline_head_bytes = 0;

    {
        const volume = try Remote.create(allocator, mock.store(), options);
        defer volume.abandon();
        var gate: Gate = .{};
        defer gate.release.set(io);
        mock.beforeBasePut(.{ .context = &gate, .run = Gate.pause });

        for (0..3) |id| try writeBatch(volume, id, &a);
        try gate.entered.waitTimeout(io, Gate.timeout);
        try writeBatch(volume, 0, &b);
        try testing.expectEqual(4, volume.head.deltas.len);
        try testing.expectEqual(0, volume.stats.compactions);
        gate.release.set(io);
        try waitForBase(volume);

        var check = CheckReferences{ .store = mock.store(), .head = volume.head };
        mock.beforeHeadCas(.{ .context = &check, .run = CheckReferences.check });
        try writeBatch(volume, 3, &b);
        try testing.expectEqual(1, volume.stats.compactions);
        try testing.expectEqual(3, volume.head.baseSeq());
        try testing.expectEqual(2, volume.head.deltas.len);
        volume.waitForCleanup();
        try testing.expectEqual(4, mock.count());

        _ = try volume.discard(1);
        _ = try volume.flush();
        try waitForBase(volume);
        check.head = volume.head;
        mock.beforeHeadCas(.{ .context = &check, .run = CheckReferences.check });
        try writeBatch(volume, 4, &b);
        try testing.expectEqual(2, volume.stats.compactions);
        try testing.expectEqual(6, volume.head.baseSeq());
        try testing.expectEqual(1, volume.head.deltas.len);
        volume.waitForCleanup();
        try testing.expectEqual(3, mock.count());
    }

    const fresh = try Remote.takeover(allocator, mock.store(), options);
    defer fresh.abandon();
    try testing.expectEqual(3, fresh.stats.cold_start_gets);
    try expectBlock(fresh, 0, &b);
    try expectBlock(fresh, 1, &Format.zero);
    try expectBlock(fresh, 2, &a);
    try expectBlock(fresh, 3, &b);
    try expectBlock(fresh, 4, &b);
}

test "close publishes a waiting base at the durable sequence and abandon leaves the store alone" {
    for ([_]bool{ false, true }) |abandon| {
        var mock = Mock.init(allocator, io);
        defer mock.deinit();
        var options = config;
        options.compact_after_deltas = 2;
        options.max_inline_head_bytes = 0;
        const volume = try Remote.create(allocator, mock.store(), options);
        try writeBatch(volume, 1, &a);
        try writeBatch(volume, 2, &b);
        try waitForBase(volume);
        volume.waitForCleanup();

        const before = mock.stats();
        if (abandon) {
            volume.abandon();
            try testing.expectEqual(before, mock.stats());
        } else {
            try volume.close();
            try testing.expectEqual(2, mock.count());
            try testing.expectEqual(2, mock.stats().puts - before.puts);
            try testing.expectEqual(2, mock.stats().deletes);
        }

        const fresh = if (abandon)
            try Remote.takeover(allocator, mock.store(), options)
        else
            try Remote.open(allocator, mock.store(), options);
        defer fresh.abandon();
        try testing.expectEqual(2, fresh.durable_seq);
        try testing.expectEqual(@as(u64, if (abandon) 3 else 2), fresh.stats.cold_start_gets);
        try expectBlock(fresh, 1, &a);
        try expectBlock(fresh, 2, &b);
    }
}

test "a fenced writer joins a blocked base upload and removes its unused base" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 2;
    options.max_inline_head_bytes = 0;

    const stale = try Remote.create(allocator, mock.store(), options);
    var gate: Gate = .{};
    defer gate.release.set(io);
    mock.beforeBasePut(.{ .context = &gate, .run = Gate.pause });
    try writeBatch(stale, 0, &a);
    try writeBatch(stale, 1, &a);
    try gate.entered.waitTimeout(io, Gate.timeout);

    options.owner_id += 1;
    options.async_compaction = false;
    const winner = try Remote.takeover(allocator, mock.store(), options);
    try writeBatch(winner, 1, &b);
    _ = try stale.write(2, &a);
    try testing.expectError(error.Fenced, stale.flush());
    try testing.expectError(error.Fenced, stale.write(3, &b));

    const before = mock.count();
    gate.release.set(io);
    try stale.close();
    try testing.expectEqual(before, mock.count());
    try winner.close();

    const fresh = try Remote.open(allocator, mock.store(), options);
    defer fresh.abandon();
    try expectBlock(fresh, 0, &a);
    try expectBlock(fresh, 1, &b);
    try expectBlock(fresh, 2, &Format.zero);
}

test "an inline write flood stays within twice the total chain threshold across wipes" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 2;

    for (0..4) |epoch| {
        const volume = if (epoch == 0)
            try Remote.create(allocator, mock.store(), options)
        else
            try Remote.takeover(allocator, mock.store(), options);
        defer volume.abandon();
        try testing.expect(volume.stats.cold_start_gets <= 2);
        try testing.expectEqual(epoch * 20, volume.durable_seq);

        for (0..20) |id| {
            try writeBatch(volume, id % options.block_count, if (epoch % 2 == 0) &a else &b);
            try testing.expect(volume.head.deltas.len <= 16);
        }
        try testing.expect(volume.stats.compactions > 0);
    }
}

test "a damaged spill extent cannot become a zero block or enter a base" {
    var tree = try BlockTree.init(allocator, 4, .{ .io = io, .cache_blocks = 1 });
    defer tree.deinit();
    try tree.set(0, &a);
    try tree.set(1, &b);

    var data: Remote.Block = undefined;
    try tree.cache.?.spill.writePositionalAll(io, &Format.zero, 0);
    try testing.expectError(error.Corrupt, tree.read(0, &data));
    try tree.cache.?.spill.setLength(io, 0);
    try testing.expectError(error.Corrupt, tree.readNoPromote(0, &data));
    try tree.read(1, &data);
    try testing.expectEqualSlices(u8, &b, &data);
    tree.clear(0);
    try tree.read(0, &data);
    try testing.expectEqualSlices(u8, &Format.zero, &data);
}

test "canceled compaction retries at the delta limit without failing the next flush" {
    const Cancel = struct {
        fn run(ctx: *anyopaque) !void {
            try Gate.pause(ctx);
            return error.Canceled;
        }
    };

    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 1;
    options.max_inline_head_bytes = 0;
    const volume = try Remote.create(allocator, mock.store(), options);
    defer volume.abandon();

    var gate: Gate = .{};
    defer gate.release.set(io);
    mock.beforeBasePut(.{ .context = &gate, .run = Cancel.run });
    try writeBatch(volume, 0, &a);
    try gate.entered.waitTimeout(io, Gate.timeout);
    try writeBatch(volume, 1, &b);
    gate.release.set(io);
    try writeBatch(volume, 2, &a);
    try testing.expectEqual(3, volume.durable_seq);
    try testing.expectEqual(1, volume.stats.compactions);
}

test "a failed rebuild keeps the durable prefix and retries without dropping pending writes" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 1;
    options.max_inline_head_bytes = 0;

    const volume = try Remote.create(allocator, mock.store(), options);
    defer volume.abandon();
    try writeBatch(volume, 0, &a);
    try waitForBase(volume);
    mock.inject(.fail_next_get, null);
    try writeBatch(volume, 1, &b);
    try testing.expectError(error.RequestTimeout, waitForBase(volume));

    mock.inject(.fail_next_get, null);
    try writeBatch(volume, 2, &a);
    try testing.expectError(error.RequestTimeout, waitForBase(volume));
    _ = try volume.write(3, &b);
    try testing.expectError(error.RequestTimeout, volume.flush());
    try testing.expectEqual(3, volume.durable_seq);
    try testing.expectEqual(4, try volume.flush());

    const fresh = try Remote.takeover(allocator, mock.store(), options);
    defer fresh.abandon();
    try expectBlock(fresh, 0, &a);
    try expectBlock(fresh, 1, &b);
    try expectBlock(fresh, 2, &a);
    try expectBlock(fresh, 3, &b);
}

test "takeover before a ready base is published leaves the winning delta chain intact" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 2;
    options.max_inline_head_bytes = 0;

    const stale = try Remote.create(allocator, mock.store(), options);
    try writeBatch(stale, 0, &a);
    try writeBatch(stale, 1, &b);
    try waitForBase(stale);
    const key = stale.ready_base.?.base_ref.key;

    options.owner_id += 1;
    const winner = try Remote.takeover(allocator, mock.store(), options);
    try testing.expectError(error.Fenced, stale.close());
    try testing.expectError(error.ObjectNotFound, mock.store().getWithEtag(allocator, key.slice()));
    try winner.close();

    const fresh = try Remote.open(allocator, mock.store(), options);
    defer fresh.abandon();
    try expectBlock(fresh, 0, &a);
    try expectBlock(fresh, 1, &b);
}

test "flush returns without waiting for superseded-object deletes while close drains them" {
    const BlockingDeleteStore = struct {
        inner: RemoteStore,
        gate: Gate = .{},

        fn store(self: *@This()) RemoteStore {
            return .{
                .context = self,
                .io = self.inner.io,
                .vtable = &.{ .putConditional = put, .getWithEtag = get, .delete = remove },
            };
        }

        fn put(ctx: *anyopaque, alloc: std.mem.Allocator, key: []const u8, data: []const u8, condition: R2.Condition) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.putConditional(alloc, key, data, condition);
        }

        fn get(ctx: *anyopaque, alloc: std.mem.Allocator, key: []const u8) !RemoteStore.Object {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.getWithEtag(alloc, key);
        }

        fn remove(ctx: *anyopaque, key: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.gate.entered.set(self.inner.io);
            try self.gate.release.waitTimeout(self.inner.io, Gate.timeout);
            return self.inner.delete(key);
        }
    };

    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var wrapper = BlockingDeleteStore{ .inner = mock.store() };
    defer wrapper.gate.release.set(io);

    var options = config;
    options.compact_after_deltas = 2;
    options.max_inline_head_bytes = 0;
    const volume = try Remote.create(allocator, wrapper.store(), options);
    {
        errdefer volume.abandon();
        try writeBatch(volume, 0, &a);
        try writeBatch(volume, 1, &b);
        try waitForBase(volume);
        try writeBatch(volume, 2, &a);
        try wrapper.gate.entered.waitTimeout(io, Gate.timeout);
    }
    try testing.expectEqual(3, volume.durable_seq);
    try testing.expectEqual(0, mock.stats().deletes);

    wrapper.gate.release.set(io);
    try volume.close();
    try testing.expectEqual(2, mock.stats().deletes);
}

test "the mock counts a GET fault only when the matching request fails" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    const volume = try Remote.create(allocator, mock.store(), config);
    defer volume.abandon();
    mock.inject(.fail_next_get, "head");
    try writeBatch(volume, 0, &a);
    try testing.expectEqual(0, mock.stats().get_errors);
    try testing.expectError(error.RequestTimeout, mock.store().getWithEtag(allocator, "head"));
    try testing.expectEqual(1, mock.stats().get_errors);
}

test "clean open leaves head vacant when external delta replay fails" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.max_inline_head_bytes = 0;

    const initial = try Remote.create(allocator, mock.store(), options);
    const delta_key = blk: {
        errdefer initial.abandon();
        try writeBatch(initial, 0, &a);
        break :blk initial.head.deltas[0].payload.external.key;
    };
    try initial.close();

    mock.inject(.fail_next_get, delta_key.slice());
    try testing.expectError(error.RequestTimeout, Remote.open(allocator, mock.store(), options));

    const reopened = try Remote.open(allocator, mock.store(), options);
    defer reopened.abandon();
    try expectBlock(reopened, 0, &a);
}

test "persistent compaction cancel returns Canceled instead of looping" {
    const AlwaysCancel = struct {
        mock: *Mock,

        fn run(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mock.beforeBasePut(.{ .context = self, .run = run });
            return error.Canceled;
        }
    };

    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 1;
    options.max_inline_head_bytes = 0;
    const volume = try Remote.create(allocator, mock.store(), options);
    defer volume.abandon();

    var cancel: AlwaysCancel = .{ .mock = &mock };
    mock.beforeBasePut(.{ .context = &cancel, .run = AlwaysCancel.run });
    try writeBatch(volume, 0, &a);
    try writeBatch(volume, 1, &b);
    _ = try volume.write(2, &a);
    try testing.expectError(error.Canceled, volume.flush());
}

test "clean spill eviction skips rewriting unchanged spill extents" {
    var tree = try BlockTree.init(allocator, 4, .{ .io = io, .cache_blocks = 1, .spill_dir = "/tmp" });
    defer tree.deinit();
    try tree.set(0, &a);
    try tree.set(1, &b);

    var data: Remote.Block = undefined;
    try tree.read(0, &data);
    try testing.expectEqualSlices(u8, &a, &data);

    try tree.cache.?.spill.writePositionalAll(io, &Format.zero, 0);
    try tree.read(1, &data);
    try testing.expectEqualSlices(u8, &b, &data);
    try testing.expectError(error.Corrupt, tree.read(0, &data));
}

test "inline budget pressure starts background compaction before spilling external deltas" {
    var mock = Mock.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.compact_after_deltas = 4;
    options.max_inline_head_bytes = 6 * 4163;

    const volume = try Remote.create(allocator, mock.store(), options);
    defer volume.abandon();

    for (0..5) |i| try writeBatch(volume, i, &a);
    try waitForBase(volume);
    try testing.expectEqual(0, mock.stats().gets);

    const before = mock.stats();
    try writeBatch(volume, 5, &b);
    try testing.expectEqual(1, mock.stats().puts - before.puts);
    try testing.expectEqual(1, volume.stats.compactions);
}
