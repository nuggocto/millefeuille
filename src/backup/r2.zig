const std = @import("std");
const ObjectStore = @import("object_store.zig");
const Allocator = std.mem.Allocator;
pub const Drill = @import("r2_workload.zig");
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
        if (bucket.len == 0 or bucket.len > 63 or bucket[0] == '-' or bucket[bucket.len - 1] == '-') return error.InvalidBucket;
        for (bucket) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidBucket;
        }

        if (prefix.len == 0) return .{ .bucket = bucket, .prefix = "" };
        if (prefix[0] == '/' or prefix[0] == '-' or std.mem.find(u8, prefix, "..") != null) return error.InvalidPrefix;
        const normalized = std.mem.trimEnd(u8, prefix, "/");
        var parts = std.mem.splitScalar(u8, normalized, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) return error.InvalidPrefix;
            for (part) |c| {
                if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-", c) == null) return error.InvalidPrefix;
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

    pub fn init(config: Config) !S3Store {
        const endpoint = std.mem.trimEnd(u8, config.endpoint, "/");
        const uri = std.Uri.parse(endpoint) catch return error.InvalidEndpoint;
        if (uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or
            uri.query != null or !uri.path.isEmpty()) return error.InvalidEndpoint;
        const host = endpoint[uri.scheme.len + 3 ..];
        if (!std.mem.eql(u8, uri.scheme, "https")) {
            const hostname = std.mem.sliceTo(host, ':');
            if (!std.mem.eql(u8, uri.scheme, "http") or
                (!std.mem.eql(u8, hostname, "127.0.0.1") and !std.mem.eql(u8, hostname, "localhost")))
                return error.InvalidEndpoint;
        }

        return .{
            .client = .{ .allocator = config.allocator, .io = config.io },
            .endpoint = endpoint,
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

    const Reply = struct {
        found: bool = true,
        data: ?[]u8 = null,
        etag: ?[]u8 = null,
    };

    fn request(
        self: *S3Store,
        allocator: Allocator,
        method: std.http.Method,
        key: []const u8,
        body: []const u8,
        condition: Condition,
        need_etag: bool,
    ) !Reply {
        var memory = std.heap.ArenaAllocator.init(self.client.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        const full_key = try self.namespace.fullKey(arena, key);
        const path = try std.fmt.allocPrint(arena, "/{s}/{s}", .{ self.namespace.bucket, full_key });
        const now = std.Io.Timestamp.now(self.client.io, .real).toSeconds();
        const date = SigV4.timestamp(@intCast(now));
        const signed = try SigV4.sign(arena, self.credentials, method, self.host, path, &date, body, condition);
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

        switch (method) {
            .GET => self.stats.gets += 1,
            .HEAD => self.stats.heads += 1,
            .PUT => self.stats.puts += 1,
            .DELETE => self.stats.deletes += 1,
            else => unreachable,
        }
        if (method == .PUT) {
            req.transfer_encoding = .{ .content_length = body.len };
            var writer = try req.sendBodyUnflushed(&.{});
            try writer.writer.writeAll(body);
            try writer.end();
            try req.connection.?.flush();
            self.stats.bytes_uploaded += body.len;
        } else {
            try req.sendBodiless();
        }

        var response = try req.receiveHead(&.{});
        const status = response.head.status;
        var reply: Reply = .{};
        errdefer if (reply.etag) |value| allocator.free(value);
        if (need_etag and status == .ok) {
            var iter = response.head.iterateHeaders();
            while (iter.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "etag")) {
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
            reply.data = try response.reader(&buffer).allocRemaining(allocator, .unlimited);
            self.stats.bytes_downloaded += reply.data.?.len;
            return reply;
        }

        switch (status) {
            .ok => if (need_etag and reply.etag == null) return error.MissingETag,
            .no_content => if (method != .DELETE) return error.UnexpectedStatus,
            .not_found => {
                if (method != .HEAD and method != .DELETE) return error.ObjectNotFound;
                reply.found = false;
            },
            .conflict, .precondition_failed => return if (condition == .if_absent) error.ObjectAlreadyExists else error.PreconditionFailed,
            .forbidden, .unauthorized => return error.AccessDenied,
            else => return error.UnexpectedStatus,
        }
        return reply;
    }

    pub fn putConditional(self: *S3Store, key: []const u8, data: []const u8, condition: Condition) ![]u8 {
        const reply = try self.request(self.client.allocator, .PUT, key, data, condition, true);
        return reply.etag.?;
    }

    pub fn getWithEtag(self: *S3Store, allocator: Allocator, key: []const u8) !Object {
        const reply = try self.request(allocator, .GET, key, "", .any, true);
        return .{ .data = reply.data.?, .etag = reply.etag.? };
    }

    fn from(ctx: *anyopaque) *S3Store {
        return @ptrCast(@alignCast(ctx));
    }

    fn put(ctx: *anyopaque, key: []const u8, data: []const u8) !void {
        const self = from(ctx);
        _ = try self.request(self.client.allocator, .PUT, key, data, .if_absent, false);
    }

    fn get(ctx: *anyopaque, allocator: Allocator, key: []const u8) ![]u8 {
        return (try from(ctx).request(allocator, .GET, key, "", .any, false)).data.?;
    }

    fn exists(ctx: *anyopaque, key: []const u8) !bool {
        const self = from(ctx);
        return (try self.request(self.client.allocator, .HEAD, key, "", .any, false)).found;
    }

    fn delete(ctx: *anyopaque, key: []const u8) !void {
        const self = from(ctx);
        _ = try self.request(self.client.allocator, .DELETE, key, "", .any, false);
    }
};
