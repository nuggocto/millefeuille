const std = @import("std");
const ObjectStore = @import("object_store.zig");
const Allocator = std.mem.Allocator;
pub const Drill = @import("r2_workload.zig");
pub const TestServer = @import("r2_test.zig").Mock;
pub const SigV4 = @import("sigv4.zig");
pub const Condition = SigV4.Condition;

pub const Stats = struct {
    puts: u64 = 0,
    gets: u64 = 0,
    heads: u64 = 0,
    deletes: u64 = 0,
    bytes_uploaded: u64 = 0,
    bytes_downloaded: u64 = 0,
};

pub const Namespace = struct {
    bucket: []const u8,
    prefix: []const u8,

    pub fn init(bucket: []const u8, prefix: []const u8) !Namespace {
        if (bucket.len == 0 or bucket.len > 63) return error.InvalidBucket;
        if (bucket[0] == '-' or bucket[bucket.len - 1] == '-') return error.InvalidBucket;
        for (bucket) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidBucket;
        }

        if (prefix.len == 0) return .{ .bucket = bucket, .prefix = "" };
        if (prefix[0] == '/' or prefix[0] == '-') return error.InvalidPrefix;
        if (std.mem.find(u8, prefix, "..") != null) return error.InvalidPrefix;

        const normalized = std.mem.trimEnd(u8, prefix, "/");
        var parts = std.mem.splitScalar(u8, normalized, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) return error.InvalidPrefix;
            for (part) |c| {
                const valid_char = std.ascii.isAlphanumeric(c) or
                    std.mem.findScalar(u8, "._-", c) != null;
                if (!valid_char) return error.InvalidPrefix;
            }
        }
        return .{ .bucket = bucket, .prefix = normalized };
    }

    pub fn fullKey(self: Namespace, allocator: Allocator, key: []const u8) ![]u8 {
        try ObjectStore.validateKey(key);
        if (self.prefix.len == 0) return allocator.dupe(u8, key);
        if (self.prefix.len + 1 + key.len > 1024) return error.InvalidKey;
        return std.mem.concat(allocator, u8, &.{ self.prefix, "/", key });
    }
};

pub const S3Store = struct {
    pub const Config = struct {
        allocator: Allocator,
        io: std.Io,
        endpoint: []const u8,
        bucket: []const u8,
        prefix: []const u8 = "",
        access_key_id: []const u8,
        secret_access_key: []const u8,
        session_token: ?[]const u8 = null,
        region: []const u8 = "auto",
        timeout_ms: ?u32 = null,
        max_get_bytes: usize = 256 * 1024 * 1024,
    };

    pub const Object = struct {
        data: []u8,
        etag: []u8,

        pub fn deinit(self: Object, allocator: Allocator) void {
            allocator.free(self.data);
            allocator.free(self.etag);
        }
    };

    client: std.http.Client,
    endpoint: []const u8,
    host: []const u8,
    namespace: Namespace,
    credentials: SigV4.Credentials,
    stats: Stats = .{},
    timeout_ms: ?u32 = null,
    max_get_bytes: usize,

    pub fn init(config: Config) !S3Store {
        const endpoint = std.mem.trimEnd(u8, config.endpoint, "/");
        const uri = std.Uri.parse(endpoint) catch return error.InvalidEndpoint;
        if (uri.host == null or uri.user != null or uri.password != null) {
            return error.InvalidEndpoint;
        }
        if (uri.fragment != null or uri.query != null or !uri.path.isEmpty()) {
            return error.InvalidEndpoint;
        }

        const host = endpoint[uri.scheme.len + 3 ..];
        if (!std.mem.eql(u8, uri.scheme, "https")) {
            const hostname = std.mem.sliceTo(host, ':');
            const is_loopback = std.mem.eql(u8, hostname, "127.0.0.1") or
                std.mem.eql(u8, hostname, "localhost");
            if (!std.mem.eql(u8, uri.scheme, "http") or !is_loopback) {
                return error.InvalidEndpoint;
            }
        }

        return .{
            .client = .{ .allocator = config.allocator, .io = config.io },
            .endpoint = endpoint,
            .timeout_ms = config.timeout_ms,
            .max_get_bytes = config.max_get_bytes,
            .host = host,
            .namespace = try Namespace.init(config.bucket, config.prefix),
            .credentials = .{
                .access_key_id = config.access_key_id,
                .secret_access_key = config.secret_access_key,
                .region = config.region,
                .session_token = config.session_token,
            },
        };
    }

    pub fn deinit(self: *S3Store) void {
        self.client.deinit();
    }

    pub fn store(self: *S3Store) ObjectStore {
        return .{
            .context = self,
            .vtable = &.{ .put = put, .get = get, .exists = exists, .delete = delete },
        };
    }

    const EtagMode = enum { none, required };

    const Reply = struct {
        found: bool = true,
        data: ?[]u8 = null,
        etag: ?[]u8 = null,
    };

    fn timeoutError(method: std.http.Method) error{ OutcomeUnknown, RequestTimeout } {
        return if (method == .PUT) error.OutcomeUnknown else error.RequestTimeout;
    }

    fn mapTransportError(method: std.http.Method, err: anyerror) anyerror {
        return switch (err) {
            error.ReadFailed,
            error.WriteFailed,
            error.WouldBlock,
            error.Timeout,
            error.ConnectionTimedOut,
            => timeoutError(method),
            else => err,
        };
    }

    fn drainBounded(req: *std.http.Client.Request, response: *std.http.Client.Response) void {
        const limit: usize = 64 * 1024;
        if (req.method == .HEAD) return;

        if (req.response_content_length) |len| {
            if (len == 0) return;
            if (len > limit) {
                if (req.connection) |conn| conn.closing = true;
                return;
            }
        }

        var buffer: [4096]u8 = undefined;
        const reader = response.reader(&buffer);
        const drained = reader.discard(.limited(limit)) catch {
            if (req.connection) |conn| conn.closing = true;
            return;
        };

        if (req.reader.state != .ready or drained == limit) {
            if (req.connection) |conn| conn.closing = true;
        }
    }

    fn request(
        self: *S3Store,
        allocator: Allocator,
        method: std.http.Method,
        key: []const u8,
        body: []const u8,
        condition: Condition,
        etag_mode: EtagMode,
    ) !Reply {
        const ms = self.timeout_ms orelse {
            return self.exchange(
                allocator,
                method,
                key,
                body,
                condition,
                etag_mode,
                null,
            ) catch |err| return mapTransportError(method, err);
        };

        const io = self.client.io;
        var done: std.Io.Event = .unset;
        var task = try io.concurrent(
            exchange,
            .{ self, allocator, method, key, body, condition, etag_mode, &done },
        );

        const timeout: std.Io.Timeout = .{
            .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) },
        };
        done.waitTimeout(io, timeout) catch |err| {
            if (task.cancel(io)) |reply| {
                if (reply.data) |data| allocator.free(data);
                if (reply.etag) |etag| allocator.free(etag);
            } else |failure| switch (failure) {
                error.PreconditionFailed, error.ObjectAlreadyExists => return failure,
                else => {},
            }

            return if (err == error.Timeout) timeoutError(method) else err;
        };

        return task.await(io) catch |err| return mapTransportError(method, err);
    }

    fn exchange(
        self: *S3Store,
        allocator: Allocator,
        method: std.http.Method,
        key: []const u8,
        body: []const u8,
        condition: Condition,
        etag_mode: EtagMode,
        done: ?*std.Io.Event,
    ) anyerror!Reply {
        defer if (done) |event| event.set(self.client.io);

        var memory = std.heap.ArenaAllocator.init(self.client.allocator);
        defer memory.deinit();
        const arena = memory.allocator();

        const full_key = try self.namespace.fullKey(arena, key);
        const path = try std.fmt.allocPrint(
            arena,
            "/{s}/{s}",
            .{ self.namespace.bucket, full_key },
        );
        const now = std.Io.Timestamp.now(self.client.io, .real).toSeconds();
        if (now < 0 or now >= 253_402_300_800) return error.InvalidTimestamp;

        const date = SigV4.timestamp(@intCast(now));
        const signed = if (std.mem.startsWith(u8, self.endpoint, "https://"))
            try SigV4.signUnsigned(
                arena,
                self.credentials,
                method,
                self.host,
                path,
                &date,
                condition,
            )
        else
            try SigV4.sign(
                arena,
                self.credentials,
                method,
                self.host,
                path,
                &date,
                body,
                condition,
            );

        const url = try std.mem.concat(arena, u8, &.{ self.endpoint, signed.path });
        var req = try self.client.request(method, try std.Uri.parse(url), .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .host = .{ .override = self.host },
                .authorization = .{ .override = signed.authorization },
                .accept_encoding = .omit,
            },
            .extra_headers = signed.headers,
        });
        defer req.deinit();

        var keep_connection = false;
        errdefer if (!keep_connection) {
            if (req.connection) |conn| conn.closing = true;
        };

        switch (method) {
            .GET => _ = @atomicRmw(u64, &self.stats.gets, .Add, 1, .monotonic),
            .HEAD => _ = @atomicRmw(u64, &self.stats.heads, .Add, 1, .monotonic),
            .PUT => _ = @atomicRmw(u64, &self.stats.puts, .Add, 1, .monotonic),
            .DELETE => _ = @atomicRmw(u64, &self.stats.deletes, .Add, 1, .monotonic),
            else => unreachable,
        }

        if (method == .PUT) {
            req.transfer_encoding = .{ .content_length = body.len };
            var writer = try req.sendBodyUnflushed(&.{});
            try writer.writer.writeAll(body);
            try writer.end();
            try req.connection.?.flush();
            _ = @atomicRmw(u64, &self.stats.bytes_uploaded, .Add, body.len, .monotonic);
        } else {
            try req.sendBodiless();
        }

        var response = req.receiveHead(&.{}) catch |err| switch (err) {
            error.HttpConnectionClosing, error.HttpRequestTruncated, error.ReadFailed => {
                if (method == .PUT) return error.OutcomeUnknown;
                return err;
            },
            else => return err,
        };

        const status = response.head.status;
        var reply: Reply = .{};
        errdefer if (reply.etag) |value| allocator.free(value);

        const need_etag = etag_mode == .required;
        if (need_etag and status == .ok) {
            var iter = response.head.iterateHeaders();
            while (iter.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "etag")) {
                    if (!SigV4.validValue(header.value)) return error.InvalidETag;
                    reply.etag = try allocator.dupe(u8, header.value);
                    break;
                }
            }
        }

        if (status == .no_content or status == .not_modified or status.class() == .informational) {
            req.response_content_length = 0;
            req.response_transfer_encoding = .none;
        }

        if (status == .ok and method == .GET) {
            if (need_etag and reply.etag == null) return error.MissingETag;

            var buffer: [4096]u8 = undefined;
            const limit: std.Io.Limit = .limited(self.max_get_bytes);
            reply.data = try response.reader(&buffer).allocRemaining(allocator, limit);
            _ = @atomicRmw(
                u64,
                &self.stats.bytes_downloaded,
                .Add,
                reply.data.?.len,
                .monotonic,
            );
            return reply;
        }

        switch (status) {
            .ok => {
                if (need_etag and reply.etag == null) return error.MissingETag;
                drainBounded(&req, &response);
            },

            .no_content => if (method != .DELETE) return error.UnexpectedStatus,

            .not_found => {
                drainBounded(&req, &response);
                if (method != .HEAD and method != .DELETE) {
                    keep_connection = true;
                    return error.ObjectNotFound;
                }
                reply.found = false;
            },

            .conflict, .precondition_failed => {
                drainBounded(&req, &response);
                keep_connection = true;
                return if (condition == .if_absent)
                    error.ObjectAlreadyExists
                else
                    error.PreconditionFailed;
            },

            .request_timeout, .gateway_timeout => return timeoutError(method),
            .forbidden, .unauthorized => return error.AccessDenied,
            else => return error.UnexpectedStatus,
        }

        return reply;
    }

    pub fn remoteStore(self: *S3Store) @import("../remote/remote_store.zig") {
        return .{
            .context = self,
            .io = self.client.io,
            .vtable = &.{ .putConditional = conditional, .getWithEtag = fetch, .delete = delete },
        };
    }

    fn conditional(
        ctx: *anyopaque,
        allocator: Allocator,
        key: []const u8,
        data: []const u8,
        condition: Condition,
    ) ![]u8 {
        const reply = try from(ctx).request(allocator, .PUT, key, data, condition, .required);
        return reply.etag.?;
    }

    fn fetch(ctx: *anyopaque, allocator: Allocator, key: []const u8) !Object {
        return from(ctx).getWithEtag(allocator, key);
    }

    pub fn putConditional(
        self: *S3Store,
        key: []const u8,
        data: []const u8,
        condition: Condition,
    ) ![]u8 {
        return conditional(self, self.client.allocator, key, data, condition);
    }

    pub fn getWithEtag(self: *S3Store, allocator: Allocator, key: []const u8) !Object {
        const reply = try self.request(allocator, .GET, key, "", .any, .required);
        return .{ .data = reply.data.?, .etag = reply.etag.? };
    }

    fn from(ctx: *anyopaque) *S3Store {
        return @ptrCast(@alignCast(ctx));
    }

    fn put(ctx: *anyopaque, key: []const u8, data: []const u8) !void {
        const self = from(ctx);
        _ = try self.request(self.client.allocator, .PUT, key, data, .if_absent, .none);
    }

    fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) ![]u8 {
        return (try from(ctx).request(allocator, .GET, key, "", .any, .none)).data.?;
    }

    fn exists(ctx: *anyopaque, key: []const u8) !bool {
        const self = from(ctx);
        return (try self.request(self.client.allocator, .HEAD, key, "", .any, .none)).found;
    }

    fn delete(ctx: *anyopaque, key: []const u8) !void {
        const self = from(ctx);
        _ = try self.request(self.client.allocator, .DELETE, key, "", .any, .none);
    }
};
