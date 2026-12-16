const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const net = std.Io.net;
const R2 = @import("r2.zig");
const CfR2Store = @import("cf_r2.zig");
const Drill = @import("r2_workload.zig");

pub const Mock = struct {
    listener: net.Server,
    host: []const u8,
    objects: std.StringHashMapUnmanaged([]const u8) = .empty,
    failure: ?anyerror = null,
    dropped_reply: bool = false,
    thread: ?std.Thread = null,

    pub fn start(self: *Mock, arena: std.mem.Allocator) !R2.S3Store {
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .listener = try address.listen(io, .{}), .host = undefined };
        errdefer self.listener.deinit(io);
        self.host = try std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{self.listener.socket.address.getPort()});
        const endpoint = try std.mem.concat(arena, u8, &.{ "http:/", "/", self.host });
        var s3 = try R2.S3Store.init(.{
            .allocator = allocator,
            .io = io,
            .endpoint = endpoint,
            .bucket = "test-bucket",
            .prefix = "lab/drill/",
            .access_key_id = "test",
            .secret_access_key = "secret",
            .session_token = "session",
        });
        errdefer s3.deinit();
        self.thread = try std.Thread.spawn(.{}, Mock.serve, .{ self, arena });
        return s3;
    }

    pub fn stop(self: *Mock) void {
        const thread = self.thread orelse return;
        _ = std.os.linux.shutdown(self.listener.socket.handle, std.os.linux.SHUT.RDWR);
        thread.join();
        self.thread = null;
    }

    fn serve(self: *Mock, arena: std.mem.Allocator) void {
        while (true) {
            const stream = self.listener.accept(io) catch |err| {
                if (err != error.SocketNotListening) self.failure = err;
                return;
            };
            defer stream.close(io);
            self.handle(arena, stream) catch |err| {
                self.failure = err;
                return;
            };
        }
    }

    fn handle(self: *Mock, arena: std.mem.Allocator, stream: net.Stream) !void {
        var in_buf: [8192]u8 = undefined;
        var out_buf: [8192]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        var writer = stream.writer(io, &out_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        const key = try arena.dupe(u8, req.head.target);
        try testing.expect(std.mem.startsWith(u8, key, "/test-bucket/lab/drill/"));

        var headers: std.StringHashMapUnmanaged([]const u8) = .empty;
        var iter = req.iterateHeaders();
        while (iter.next()) |header| {
            try headers.put(arena, try std.ascii.allocLowerString(arena, header.name), try arena.dupe(u8, header.value));
        }
        try testing.expectEqualStrings(self.host, headers.get("host") orelse return error.MissingHost);
        const date = headers.get("x-amz-date") orelse return error.MissingDate;
        try testing.expect(date.len == 16 and date[8] == 'T' and date[15] == 'Z');
        try testing.expectEqualStrings("session", headers.get("x-amz-security-token") orelse return error.MissingToken);
        var condition: R2.Condition = .any;
        if (headers.get("if-none-match")) |value| {
            try testing.expectEqualStrings("*", value);
            condition = .if_absent;
        }
        if (headers.get("if-match")) |value| condition = .{ .if_match = value };

        const method = req.head.method;
        const body = if (method == .PUT) try req.readerExpectNone(&.{}).allocRemaining(arena, .limited(512 * 1024)) else "";
        try testing.expectEqualStrings(&R2.SigV4.shaHex(body), headers.get("x-amz-content-sha256") orelse return error.MissingHash);
        const signed = try R2.SigV4.sign(arena, .{
            .access_key_id = "test",
            .secret_access_key = "secret",
            .session_token = "session",
        }, method, self.host, key, date[0..16], body, condition);
        try testing.expectEqualStrings(signed.authorization, headers.get("authorization") orelse return error.MissingSignature);

        const prior = self.objects.get(key);
        const etag = if (prior) |data| try std.fmt.allocPrint(arena, "\"{s}\"", .{R2.SigV4.shaHex(data)}) else "";
        var status: std.http.Status = .ok;
        var result: []const u8 = "";
        switch (method) {
            .PUT => {
                if (std.mem.endsWith(u8, key, "/remote/head")) {
                    if (prior == null) {
                        try testing.expect(condition == .if_absent);
                    } else {
                        try testing.expect(condition == .if_match);
                    }
                }
                if (condition == .if_absent and prior != null) {
                    status = .precondition_failed;
                } else if (condition == .if_match and !std.mem.eql(u8, condition.if_match, etag)) {
                    status = .precondition_failed;
                } else if (std.mem.endsWith(u8, key, "/conflict")) {
                    status = .conflict;
                } else {
                    if (!std.mem.endsWith(u8, key, "/head")) try testing.expect(condition == .if_absent);
                    try self.objects.put(arena, key, body);
                    if (std.mem.endsWith(u8, key, "/remote/head") and prior != null and !self.dropped_reply) {
                        self.dropped_reply = true;
                        return;
                    }
                    if (std.mem.startsWith(u8, key, "/test-bucket/lab/drill/lost/")) status = .internal_server_error;
                }
            },
            .GET, .HEAD => if (prior) |data| {
                result = data;
            } else {
                status = .not_found;
            },
            .DELETE => status = if (self.objects.remove(key)) .no_content else .not_found,
            else => return error.UnexpectedMethod,
        }

        const tag = if (method == .PUT) try std.fmt.allocPrint(arena, "\"{s}\"", .{R2.SigV4.shaHex(body)}) else etag;
        try req.respond(result, .{
            .keep_alive = false,
            .status = status,
            .extra_headers = &.{.{ .name = "ETag", .value = tag }},
        });
    }
};

test "loopback S3 enforces conditional headers, opaque ETags and the online backup drill" {
    var memory = std.heap.ArenaAllocator.init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var mock: Mock = undefined;
    var s3 = try mock.start(arena);
    defer mock.listener.deinit(io);
    defer mock.stop();
    defer s3.deinit();

    const store = s3.store();
    try testing.expectError(error.InvalidKey, store.put("../bad", ""));
    try testing.expect(!try store.exists("head"));
    const etag = try s3.putConditional("head", "abc", .any);
    defer allocator.free(etag);
    try testing.expect(try store.exists("head"));
    try testing.expectError(error.ObjectAlreadyExists, store.put("head", "xyz"));
    s3.timeout_ms = 5000;
    try testing.expectError(error.ObjectAlreadyExists, store.put("conflict", "x"));
    try testing.expectError(error.PreconditionFailed, s3.putConditional("head", "new", .{ .if_match = "\"wrong\"" }));
    s3.timeout_ms = null;
    const limit = s3.max_get_bytes;
    s3.max_get_bytes = 2;
    try testing.expectError(error.StreamTooLong, s3.getWithEtag(allocator, "head"));
    s3.max_get_bytes = limit;
    const current = try s3.getWithEtag(allocator, "head");
    defer current.deinit(allocator);
    try testing.expectEqualStrings("abc", current.data);
    try testing.expectEqualStrings(etag, current.etag);
    const updated = try s3.putConditional("head", "new", .{ .if_match = current.etag });
    defer allocator.free(updated);
    try testing.expect(!std.mem.eql(u8, updated, etag));
    try store.delete("head");
    try store.delete("head");
    try testing.expectError(error.ObjectNotFound, store.get(allocator, "head"));
    try testing.expectEqual(R2.Stats{ .puts = 5, .heads = 2, .gets = 3, .deletes = 2, .bytes_uploaded = 13, .bytes_downloaded = 3 }, s3.stats);

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var report: Drill.Report = .{};
    try Drill.run(allocator, io, tmp.dir, store, &report);
    try testing.expectEqual(7, report.uploaded);
    try testing.expectEqual(report.uploaded, report.deleted);

    var failed = testing.tmpDir(.{ .iterate = true });
    defer failed.cleanup();
    s3.namespace = try R2.Namespace.init("test-bucket", "lab/drill/lost");
    try testing.expectError(error.UnexpectedStatus, Drill.run(allocator, io, failed.dir, store, &report));
    try testing.expectEqual(0, report.uploaded);
    try testing.expectEqual(1, report.deleted);
    mock.stop();
    if (mock.failure) |err| return err;
    try testing.expectEqual(0, mock.objects.count());
}

const mock_cf =
    \\#!/usr/bin/env python3
    \\import json, pathlib, sys
    \\args = sys.argv[1:]
    \\assert args[:2] == ["r2", "objects"] and args[-1] == "-q"
    \\op = args[2]
    \\base = pathlib.Path(__file__).parent / "bucket"
    \\if op == "list":
    \\    assert args[3:6] == ["--bucket-name", "test-bucket", "--prefix"]
    \\    prefix = args[6]
    \\    assert prefix.startswith("lab/drill/")
    \\    print(json.dumps([{"key": "lab/drill/" + f.name} for f in base.iterdir() if ("lab/drill/" + f.name).startswith(prefix)]))
    \\    sys.exit(0)
    \\key = args[3]
    \\assert key.startswith("lab/drill/") and args[4:6] == ["--bucket-name", "test-bucket"]
    \\path = base / key.split("/")[-1]
    \\if op == "put":
    \\    assert args[6] == "--file" and not path.exists()
    \\    path.write_bytes(pathlib.Path(args[7]).read_bytes())
    \\elif not path.exists():
    \\    sys.exit("404 Object not found")
    \\elif op == "get":
    \\    sys.stdout.buffer.write(path.read_bytes())
    \\elif op == "delete":
    \\    assert args[6] == "-f"
    \\    path.unlink()
    \\else:
    \\    sys.exit("unexpected command")
;

test "mock cf CLI preserves binary data, matches complete keys and runs the online backup drill" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "bucket", .default_dir);
    try tmp.dir.createDir(io, "scratch", .default_dir);
    const scratch = try tmp.dir.openDir(io, "scratch", .{ .iterate = true });
    defer scratch.close(io);
    {
        const file = try tmp.dir.createFile(io, "cf", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, mock_cf);
    }
    const path = try tmp.dir.realPathFileAlloc(io, "cf", allocator);
    defer allocator.free(path);
    var adapter = try CfR2Store.init(.{
        .allocator = allocator,
        .io = io,
        .bucket = "test-bucket",
        .prefix = "lab/drill",
        .cf_bin = path,
        .scratch_dir = scratch,
    });
    const store = adapter.store();
    try testing.expectError(error.InvalidKey, store.get(allocator, "bad/path"));
    const bytes = "\x00\xff\n\x01\x00";
    try store.put("alphabet", bytes);
    try testing.expect(!try store.exists("alpha"));
    try testing.expect(try store.exists("alphabet"));
    try testing.expectError(error.ObjectAlreadyExists, store.put("alphabet", "replacement"));
    const got = try store.get(allocator, "alphabet");
    defer allocator.free(got);
    try testing.expectEqualSlices(u8, bytes, got);
    try store.delete("alphabet");
    try store.delete("alphabet");
    try testing.expectError(error.ObjectNotFound, store.get(allocator, "alphabet"));
    try testing.expectEqual(R2.Stats{ .puts = 1, .heads = 4, .gets = 2, .deletes = 2, .bytes_uploaded = 5, .bytes_downloaded = 5 }, adapter.stats);

    var report: Drill.Report = .{};
    try Drill.run(allocator, io, tmp.dir, store, &report);
    try testing.expectEqual(7, report.uploaded);
    try testing.expectEqual(report.uploaded, report.deleted);
    const bucket = try tmp.dir.openDir(io, "bucket", .{ .iterate = true });
    defer bucket.close(io);
    for ([_]std.Io.Dir{ scratch, bucket }) |dir| {
        var entries = dir.iterate();
        try testing.expect(try entries.next(io) == null);
    }
}

test "R2 rejects unsafe prefixes and buckets" {
    for ([_][]const u8{ "", "-flag", "a/b", "a b", "a\x00b", ".." }) |bucket| {
        try testing.expectError(error.InvalidBucket, R2.Namespace.init(bucket, "lab"));
    }
    for ([_][]const u8{ "/lab", "lab/../escape", "-flag", "a b", "a/./b", "a\x00b" }) |prefix| {
        try testing.expectError(error.InvalidPrefix, R2.Namespace.init("test", prefix));
    }
}

test "stalled loopback S3 replies time out with distinct PUT outcomes" {
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    const endpoint = try std.fmt.allocPrint(allocator, "http:/" ++ "/127.0.0.1:{d}", .{listener.socket.address.getPort()});
    defer allocator.free(endpoint);

    var s3 = try R2.S3Store.init(.{
        .allocator = allocator,
        .io = io,
        .endpoint = endpoint,
        .bucket = "test-bucket",
        .access_key_id = "test",
        .secret_access_key = "secret",
        .timeout_ms = 50,
    });
    defer s3.deinit();

    const Watchdog = struct {
        fn run(server: *net.Server, done: *std.Io.Event) void {
            done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
                _ = std.os.linux.shutdown(server.socket.handle, std.os.linux.SHUT.RDWR);
            };
        }
    };
    var done: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Watchdog.run, .{ &listener, &done });
    defer thread.join();
    defer done.set(io);

    const start = std.Io.Timestamp.now(io, .awake);
    try testing.expectError(error.OutcomeUnknown, s3.putConditional("head", "abc", .if_absent));
    try testing.expectError(error.RequestTimeout, s3.getWithEtag(allocator, "head"));
    try testing.expectError(error.RequestTimeout, s3.store().exists("head"));
    try testing.expectError(error.RequestTimeout, s3.store().delete("head"));
    try testing.expect(start.durationTo(.now(io, .awake)).toMilliseconds() < 4000);
}
