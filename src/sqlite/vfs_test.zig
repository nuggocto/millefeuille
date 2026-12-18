const std = @import("std");
const mf = @import("millefeuille");
const Vfs = @import("vfs.zig");
const c = Vfs.c;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const config = mf.Remote.Config{ .volume_id = 1, .owner_id = 1, .block_count = 64 };

const Session = struct {
    vfs: Vfs,
    db: Vfs.Db,

    fn start(self: *Session, remote: *mf.Remote, mode: Vfs.Mode, name: [:0]const u8) !void {
        errdefer remote.abandon();
        try self.vfs.register(remote, name);
        errdefer self.vfs.unregister();
        self.db = try self.vfs.open("db", mode);
    }

    fn wipe(self: *Session) void {
        self.vfs.abandon(self.db);
    }

    fn verify(self: *Session, rows: []const u8) !void {
        try Vfs.expectText(self.db, "PRAGMA integrity_check", "ok");
        try Vfs.expectText(self.db, "SELECT coalesce(group_concat(id || '=' || v, ','),'') FROM (SELECT * FROM t ORDER BY id)", rows);
    }
};

const schema = "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES(1,'first')";
const changes =
    \\BEGIN;
    \\INSERT INTO t VALUES(2,'second'), (3,'third');
    \\UPDATE t SET v='updated' WHERE id=1;
    \\DELETE FROM t WHERE id=2;
    \\COMMIT;
;

const JournalProbe = struct {
    mock: *mf.MockRemoteStore,
    remote: *mf.Remote,
    original: mf.Remote.Block,
    journal_synced: bool = false,
    database_synced: bool = false,
    deletion: bool = false,
    interrupt: bool,

    fn arm(self: *JournalProbe) void {
        self.mock.beforeHeadCas(.{ .context = self, .run = observe });
    }

    fn observe(ctx: *anyopaque) !void {
        const self: *JournalProbe = @ptrCast(@alignCast(ctx));
        var files = try Vfs.Files.init(self.remote);
        defer files.deinit();

        var page: mf.Remote.Block = undefined;
        _ = try files.read(try files.open("db", .existing), 4096, &page);
        const changed = !std.mem.eql(u8, &page, &self.original);
        if (!files.exists("db-journal")) {
            try testing.expect(changed and self.database_synced);
            self.deletion = true;
            if (self.interrupt) self.mock.inject(.drop_put_reply_before_commit, "head");
            return;
        }

        const journal = try files.open("db-journal", .existing);
        var magic: [8]u8 = undefined;
        _ = try files.read(journal, 0, &magic);
        const hot = std.mem.eql(u8, &magic, &.{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 });
        if (changed) {
            try testing.expect(self.journal_synced and hot);
            self.database_synced = true;
        } else if (hot) {
            self.journal_synced = true;
        }
        self.arm();
    }
};

fn rollbackProbe(interrupt: bool) !u64 {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var session: Session = undefined;
    const remote = try mf.Remote.create(allocator, store, config);
    var batches: u64 = 0;
    {
        try session.start(remote, .delete_extra, "rollback");
        defer session.wipe();
        try Vfs.exec(session.db, schema);
        try Vfs.expectText(session.db, "PRAGMA synchronous", "3");

        var probe = JournalProbe{ .mock = &mock, .remote = remote, .original = undefined, .interrupt = interrupt };
        const files = &session.vfs.files;
        _ = try files.read(try files.open("db", .existing), 4096, &probe.original);
        probe.arm();

        const before = remote.stats.batches;
        const rc = c.sqlite3_exec(session.db, changes, null, null, null);
        try testing.expect(probe.deletion);
        if (interrupt) {
            try testing.expect(rc != c.SQLITE_OK);
            try testing.expectEqual(mf.Remote.Status.recovery_required, remote.status);
        } else {
            try testing.expectEqual(c.SQLITE_OK, rc);
            try testing.expectEqual(remote.accepted_seq, remote.durable_seq);
        }
        batches = remote.stats.batches - before;
    }

    const fresh = try mf.Remote.takeover(allocator, store, config);
    {
        errdefer fresh.abandon();
        var files = try Vfs.Files.init(fresh);
        defer files.deinit();
        try testing.expectEqual(interrupt, files.exists("db-journal"));
    }
    try session.start(fresh, .delete_extra, "rollback");
    defer session.wipe();
    try session.verify(if (interrupt) "1=first" else "1=updated,3=third");
    try testing.expect(!session.vfs.files.exists("db-journal"));
    return batches;
}

test "DELETE EXTRA publishes a hot journal before database pages and durably removes it before success" {
    try testing.expect(try rollbackProbe(false) >= 3);
}

test "lost publication of journal deletion fails COMMIT and SQLite rolls back the durable changed page" {
    _ = try rollbackProbe(true);
}

test "an uncommitted transaction disappears after a wipe" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    var session: Session = undefined;
    {
        try session.start(try mf.Remote.create(allocator, mock.store(), config), .delete_extra, "uncommitted");
        defer session.wipe();
        try Vfs.exec(session.db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); BEGIN; INSERT INTO t VALUES(1,'lost')");
        try Vfs.expectText(session.db, "SELECT count(*) FROM t", "1");
    }

    try session.start(try mf.Remote.takeover(allocator, mock.store(), config), .delete_extra, "uncommitted");
    defer session.wipe();
    try session.verify("");
}

test "exclusive WAL FULL publishes one batch per steady commit and survives wipes around a checkpoint" {
    const rollback_batches = try rollbackProbe(false);
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var session: Session = undefined;

    {
        const remote = try mf.Remote.create(allocator, store, config);
        try session.start(remote, .wal_exclusive, "wal");
        defer session.wipe();

        try Vfs.exec(session.db, schema);
        try Vfs.expectText(session.db, "PRAGMA synchronous", "2");

        const before = remote.stats.batches;
        try Vfs.exec(session.db, changes);
        const batches = remote.stats.batches - before;
        try testing.expectEqual(1, batches);
        try testing.expect(batches < rollback_batches);
    }

    {
        try session.start(try mf.Remote.takeover(allocator, store, config), .wal_exclusive, "wal");
        defer session.wipe();
        try session.verify("1=updated,3=third");
        try Vfs.exec(session.db, "PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO t VALUES(4,'fourth')");
    }

    try session.start(try mf.Remote.takeover(allocator, store, config), .wal_exclusive, "wal");
    defer session.wipe();
    try session.verify("1=updated,3=third,4=fourth");
}

test "a stale writer cannot acknowledge a commit after takeover" {
    for ([_]Vfs.Mode{ .delete_extra, .wal_exclusive }) |mode| {
        var mock = mf.MockRemoteStore.init(allocator, io);
        defer mock.deinit();
        const store = mock.store();
        var stale: Session = undefined;
        try stale.start(try mf.Remote.create(allocator, store, config), mode, "stale");
        defer stale.wipe();
        try Vfs.exec(stale.db, schema ++ "; BEGIN; INSERT INTO t VALUES(2,'stale')");

        var owner: Session = undefined;
        var next = config;
        next.owner_id += 1;
        {
            try owner.start(try mf.Remote.takeover(allocator, store, next), mode, "owner");
            defer owner.wipe();
            try Vfs.exec(owner.db, "INSERT INTO t VALUES(3,'owner')");
            try testing.expect(c.sqlite3_exec(stale.db, "COMMIT", null, null, null) != c.SQLITE_OK);
            try testing.expectEqual(mf.Remote.Status.fenced, stale.vfs.files.remote.status);
            try owner.verify("1=first,3=owner");
        }
        try owner.start(try mf.Remote.takeover(allocator, store, next), mode, "owner");
        defer owner.wipe();
        try owner.verify("1=first,3=owner");
    }
}

test "SQLite recovers over loopback HTTP with signed S3 conditions and a dropped head reply" {
    var memory = std.heap.ArenaAllocator.init(allocator);
    defer memory.deinit();
    var server: mf.R2.TestServer = undefined;
    var s3 = try server.start(memory.allocator());
    defer server.listener.deinit(io);
    defer server.stop();
    defer s3.deinit();
    s3.namespace = try mf.R2.Namespace.init("test-bucket", "lab/drill/remote");
    s3.timeout_ms = 5000;

    var session: Session = undefined;
    {
        try session.start(try mf.Remote.create(allocator, s3.remoteStore(), config), .delete_extra, "s3");
        defer session.wipe();
        try Vfs.exec(session.db, schema);
        try Vfs.exec(session.db, changes);
    }
    try session.start(try mf.Remote.takeover(allocator, s3.remoteStore(), config), .delete_extra, "s3");
    defer session.wipe();
    try session.verify("1=updated,3=third");
    server.stop();
    if (server.failure) |err| return err;
    try testing.expect(server.dropped_reply);
}

test "unaligned writes preserve neighbors and freed blocks and partial tails read back as zero" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var small = config;
    small.block_count = 4;
    const remote = try mf.Remote.create(allocator, store, small);
    {
        errdefer remote.abandon();
        var files = try Vfs.Files.init(remote);
        defer files.deinit();

        const db = try files.open("db", .create);
        const journal = try files.open("db-journal", .create);
        try files.write(db, 4094, "abcdef");
        try files.write(db, 4095, "12");
        try files.write(journal, 0, "private");
        try testing.expectError(error.NoSpaceLeft, files.write(journal, 4096, "overflow"));
        try testing.expectEqual(7, files.fileSize(journal));

        var buf: [9]u8 = undefined;
        try testing.expectEqual(7, try files.read(db, 4093, &buf));
        try testing.expectEqualSlices(u8, "\x00a12def\x00\x00", &buf);

        try files.truncate(db, 4095);
        try files.truncate(db, 4102);
        try files.delete("db-journal", .sync_dir);
        const other = try files.open("other", .create);
        try files.write(other, 7, "x");
        try files.sync();
    }
    try remote.close();

    const fresh = try mf.Remote.open(allocator, store, small);
    defer fresh.abandon();
    var files = try Vfs.Files.init(fresh);
    defer files.deinit();
    try testing.expect(!files.exists("db-journal"));

    var buf: [8]u8 = undefined;
    const db = try files.open("db", .existing);
    try testing.expectEqual(4102, files.fileSize(db));
    try testing.expectEqual(8, try files.read(db, 4094, &buf));
    try testing.expectEqualSlices(u8, "a" ++ "\x00\x00\x00\x00\x00\x00\x00", &buf);
    try testing.expectEqual(8, try files.read(try files.open("other", .existing), 0, &buf));
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00\x00\x00\x00" ++ "x", &buf);
}

test "a small write budget covers changed directory blocks and recovery clears old mappings" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const store = mock.store();
    var options = config;
    options.block_count = 16384;
    options.max_unacked_bytes = 4 * 4096;

    {
        const remote = try mf.Remote.create(allocator, store, options);
        defer remote.abandon();
        var files = try Vfs.Files.init(remote);
        defer files.deinit();

        const db = try files.open("db", .create);
        try files.truncate(db, 950 * 4096);
        const journal = try files.open("db-journal", .create);
        try files.write(journal, 0, "saved");
        try files.sync();
    }

    options.max_unacked_bytes = config.max_unacked_bytes;
    {
        const remote = try mf.Remote.takeover(allocator, store, options);
        defer remote.abandon();
        var files = try Vfs.Files.init(remote);
        defer files.deinit();

        const db = try files.open("db", .existing);
        try testing.expectEqual(950 * 4096, files.fileSize(db));
        try files.truncate(db, 4096);
        try files.sync();
    }

    const remote = try mf.Remote.takeover(allocator, store, options);
    defer remote.abandon();
    var files = try Vfs.Files.init(remote);
    defer files.deinit();

    try testing.expectEqual(4096, files.fileSize(try files.open("db", .existing)));
    var buf: [5]u8 = undefined;
    try testing.expectEqual(buf.len, try files.read(try files.open("db-journal", .existing), 0, &buf));
    try testing.expectEqualStrings("saved", &buf);
}

test "metadata damage and duplicate block references fail closed even with a valid remote digest" {
    for ([_]bool{ false, true }) |repair_crc| {
        var mock = mf.MockRemoteStore.init(allocator, io);
        defer mock.deinit();
        const store = mock.store();
        {
            const remote = try mf.Remote.create(allocator, store, config);
            defer remote.abandon();
            var files = try Vfs.Files.init(remote);
            defer files.deinit();
            try files.write(try files.open("db", .create), 4096, "x");
            try files.sync();

            var block: mf.Remote.Block = undefined;
            try remote.read(0, &block);
            if (repair_crc) {
                const first = 16 + 264;
                @memcpy(block[first + 4 ..][0..4], block[first..][0..4]);
                const crc = std.hash.crc.@"CRC-32/ISCSI".hash(block[0..4092]);
                std.mem.writeInt(u32, block[4092..], crc, .little);
            } else {
                block[4095] ^= 1;
            }
            _ = try remote.write(0, &block);
            _ = try remote.flush();
        }

        const fresh = try mf.Remote.takeover(allocator, store, config);
        defer fresh.abandon();
        try testing.expectError(error.Corrupt, Vfs.Files.init(fresh));
    }
}

test "an exhausted write budget fails the SQL statement and blocks later publication" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    var limited = config;
    limited.max_unacked_bytes = 4096;
    var session: Session = undefined;
    try session.start(try mf.Remote.create(allocator, mock.store(), limited), .delete_extra, "budget");
    defer session.wipe();
    const before = session.vfs.files.remote.durable_seq;
    const rc = c.sqlite3_exec(session.db, "CREATE TABLE t(id INTEGER)", null, null, null);
    try testing.expect(rc != c.SQLITE_OK);
    try testing.expectError(error.RecoveryRequired, session.vfs.files.sync());
    try testing.expectEqual(before, session.vfs.files.remote.durable_seq);
}

test "exclusive WAL recovers every acknowledged row after wipes with a two-block cache" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    var options = config;
    options.cache_bytes = 2 * 4096;
    options.async_compaction = true;
    options.compact_after_deltas = 1;
    options.block_count = 256;

    const rows_per_epoch = 9;
    var session: Session = undefined;
    for (0..4) |epoch| {
        const remote = if (epoch == 0)
            try mf.Remote.create(allocator, mock.store(), options)
        else
            try mf.Remote.takeover(allocator, mock.store(), options);
        try session.start(remote, .wal_exclusive, "bounded");
        defer session.wipe();

        if (epoch == 0) try Vfs.exec(session.db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v BLOB NOT NULL)");
        try Vfs.expectText(session.db, "PRAGMA integrity_check", "ok");
        var buf: [16]u8 = undefined;
        const count = try std.fmt.bufPrint(&buf, "{d}", .{epoch * rows_per_epoch});
        try Vfs.expectText(session.db, "SELECT count(*) FROM t WHERE v = zeroblob(8192)", count);
        try testing.expect(remote.residentBlocks() <= 2);

        if (epoch == 3) break;
        for (0..rows_per_epoch) |_| {
            try Vfs.exec(session.db, "INSERT INTO t(v) VALUES(zeroblob(8192))");
            try testing.expect(remote.residentBlocks() <= 2);
        }
        try testing.expect(remote.liveBlocks() > 2);
        try testing.expect(remote.stats.cache_evictions > 0);
        try testing.expect(remote.stats.compactions > 0);
    }
}

test "a clean remote close before the first file sync leaves a valid empty catalog" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const remote = try mf.Remote.create(allocator, mock.store(), config);
    {
        errdefer remote.abandon();
        var files = try Vfs.Files.init(remote);
        defer files.deinit();
        try files.write(try files.open("db", .create), 0, "unsynced");
    }
    try remote.close();

    const fresh = try mf.Remote.open(allocator, mock.store(), config);
    defer fresh.abandon();
    var files = try Vfs.Files.init(fresh);
    defer files.deinit();
    try testing.expectError(error.FileNotFound, files.open("db", .existing));

    const other = try files.open("other", .create);
    try files.write(other, 7, "x");
    var bytes: [8]u8 = undefined;
    try testing.expectEqual(bytes.len, try files.read(other, 0, &bytes));
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00\x00\x00\x00x", &bytes);
}

test "deleting an open file defers slot reuse and VFS enforces lock and readonly contracts" {
    var mock = mf.MockRemoteStore.init(allocator, io);
    defer mock.deinit();
    const remote = try mf.Remote.create(allocator, mock.store(), config);
    defer remote.abandon();

    var vfs: Vfs = undefined;
    try vfs.register(remote, "vfs-contract");
    defer vfs.unregister();

    const p_vfs = c.sqlite3_vfs_find("vfs-contract") orelse return error.VfsNotRegistered;
    const xOpen = p_vfs.*.xOpen orelse return error.MissingCallback;
    const xDelete = p_vfs.*.xDelete orelse return error.MissingCallback;

    const first = try allocator.alignedAlloc(u8, .@"8", @intCast(p_vfs.*.szOsFile));
    defer allocator.free(first);
    @memset(first, 0);
    const second = try allocator.alignedAlloc(u8, .@"8", @intCast(p_vfs.*.szOsFile));
    defer allocator.free(second);
    @memset(second, 0);
    const ro = try allocator.alignedAlloc(u8, .@"8", @intCast(p_vfs.*.szOsFile));
    defer allocator.free(ro);
    @memset(ro, 0);

    var out_flags: c_int = 0;
    const f1: *c.sqlite3_file = @ptrCast(first.ptr);
    const f2: *c.sqlite3_file = @ptrCast(second.ptr);
    const f_ro: *c.sqlite3_file = @ptrCast(ro.ptr);

    try testing.expectEqual(c.SQLITE_OK, xOpen(p_vfs, "temp.db", f1, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_DELETEONCLOSE, &out_flags));
    try testing.expectEqual(c.SQLITE_OK, f1.pMethods.*.xWrite.?(f1, "old", 3, 0));

    try testing.expectEqual(c.SQLITE_OK, xDelete(p_vfs, "temp.db", 1));
    try testing.expectEqual(c.SQLITE_OK, xOpen(p_vfs, "temp.db", f2, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, &out_flags));
    try testing.expectEqual(c.SQLITE_OK, f2.pMethods.*.xWrite.?(f2, "new", 3, 0));

    try testing.expectEqual(c.SQLITE_OK, f1.pMethods.*.xClose.?(f1));
    var buf: [3]u8 = undefined;
    try testing.expectEqual(c.SQLITE_OK, f2.pMethods.*.xRead.?(f2, &buf, 3, 0));
    try testing.expectEqualStrings("new", &buf);

    try testing.expectEqual(c.SQLITE_OK, f2.pMethods.*.xLock.?(f2, c.SQLITE_LOCK_EXCLUSIVE));
    try testing.expectEqual(c.SQLITE_OK, f2.pMethods.*.xLock.?(f2, c.SQLITE_LOCK_SHARED));
    try testing.expectEqual(c.SQLITE_OK, f2.pMethods.*.xUnlock.?(f2, c.SQLITE_LOCK_NONE));
    try testing.expectEqual(c.SQLITE_OK, f2.pMethods.*.xClose.?(f2));

    try testing.expectEqual(c.SQLITE_OK, xOpen(p_vfs, "temp.db", f_ro, c.SQLITE_OPEN_READONLY, &out_flags));
    try testing.expectEqual(c.SQLITE_READONLY, f_ro.pMethods.*.xTruncate.?(f_ro, 0));
    try testing.expectEqual(c.SQLITE_OK, f_ro.pMethods.*.xClose.?(f_ro));
}
