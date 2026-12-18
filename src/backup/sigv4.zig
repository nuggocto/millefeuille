const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Allocator = std.mem.Allocator;

pub const Condition = union(enum) { any, if_absent, if_match: []const u8 };

pub const Credentials = struct {
    access_key_id: []const u8,
    secret_access_key: []const u8,
    session_token: ?[]const u8 = null,
    region: []const u8 = "auto",
};

pub const Signed = struct {
    path: []const u8,
    authorization: []const u8,
    headers: []const std.http.Header,
};

pub fn timestamp(seconds: u64) [16]u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year = epoch.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    var result: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&result, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year.year,              day.month.numeric(),       day.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch unreachable;
    return result;
}

fn encodePath(arena: Allocator, path: []const u8) ![]const u8 {
    const hex = "0123456789ABCDEF";
    var result: std.ArrayList(u8) = .empty;
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~/", byte) != null) {
            try result.append(arena, byte);
        } else {
            try result.appendSlice(arena, &.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
    }
    return result.items;
}

pub fn shaHex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn hmac(key: []const u8, message: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Hmac.create(&out, message, key);
    return out;
}

fn signingKey(arena: Allocator, credentials: Credentials, date: []const u8) ![32]u8 {
    const secret = try std.mem.concat(arena, u8, &.{ "AWS4", credentials.secret_access_key });
    const day = hmac(secret, date);
    const region = hmac(&day, credentials.region);
    const service = hmac(&region, "s3");
    return hmac(&service, "aws4_request");
}

pub fn validValue(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (c < 33 or c > 126) return false;
    return true;
}

pub fn sign(
    arena: Allocator,
    credentials: Credentials,
    method: std.http.Method,
    host: []const u8,
    path: []const u8,
    date: *const [16]u8,
    body: []const u8,
    condition: Condition,
) !Signed {
    return signPayload(arena, credentials, method, host, path, date, &shaHex(body), condition);
}

pub fn signUnsigned(
    arena: Allocator,
    credentials: Credentials,
    method: std.http.Method,
    host: []const u8,
    path: []const u8,
    date: *const [16]u8,
    condition: Condition,
) !Signed {
    return signPayload(arena, credentials, method, host, path, date, "UNSIGNED-PAYLOAD", condition);
}

fn signPayload(
    arena: Allocator,
    credentials: Credentials,
    method: std.http.Method,
    host: []const u8,
    path: []const u8,
    date: *const [16]u8,
    payload_hash: []const u8,
    condition: Condition,
) !Signed {
    if (!validValue(credentials.access_key_id) or !validValue(credentials.region) or
        credentials.secret_access_key.len == 0 or !validValue(host) or !validValue(date)) return error.InvalidCredentials;

    const uri = try encodePath(arena, path);
    const payload = try arena.dupe(u8, payload_hash);

    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.append(arena, .{ .name = "host", .value = host });

    switch (condition) {
        .any => {},
        .if_absent => try headers.append(arena, .{ .name = "if-none-match", .value = "*" }),
        .if_match => |etag| {
            if (!validValue(etag)) return error.InvalidETag;
            try headers.append(arena, .{ .name = "if-match", .value = etag });
        },
    }

    try headers.append(arena, .{ .name = "x-amz-content-sha256", .value = payload });
    try headers.append(arena, .{ .name = "x-amz-date", .value = date });
    if (credentials.session_token) |token| {
        if (!validValue(token)) return error.InvalidCredentials;
        try headers.append(arena, .{ .name = "x-amz-security-token", .value = token });
    }

    var canonical: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(u8) = .empty;
    try canonical.print(arena, "{s}\n{s}\n\n", .{ @tagName(method), uri });
    for (headers.items, 0..) |header, i| {
        try canonical.print(arena, "{s}:{s}\n", .{ header.name, header.value });
        if (i != 0) try names.append(arena, ';');
        try names.appendSlice(arena, header.name);
    }
    try canonical.print(arena, "\n{s}\n{s}", .{ names.items, payload });

    const hash = shaHex(canonical.items);
    const scope = try std.fmt.allocPrint(arena, "{s}/{s}/s3/aws4_request", .{ date[0..8], credentials.region });
    const message = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ date, scope, hash });
    const key = try signingKey(arena, credentials, date[0..8]);
    const signature = std.fmt.bytesToHex(hmac(&key, message), .lower);
    const auth = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{
        credentials.access_key_id, scope, names.items, signature,
    });

    return .{ .path = uri, .headers = headers.items[1..], .authorization = auth };
}

test "SigV4 canonical request, derived key and signature for a conditional session upload" {
    const testing = std.testing;
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const creds: Credentials = .{ .access_key_id = "EXAMPLE", .secret_access_key = "example-secret", .session_token = "token+/=" };
    const date = timestamp(1735787045);
    try testing.expectEqualStrings("20250102T030405Z", &date);
    const signed = try sign(arena, creds, .PUT, "example.test:9000", "/bucket/a b/+?%", &date, "hello", .if_absent);
    try testing.expectEqualStrings("/bucket/a%20b/%2B%3F%25", signed.path);
    const key = try signingKey(arena, creds, date[0..8]);
    try testing.expectEqualStrings("e9d1765ef108c74c239483f354a25eba11ed5f08c5b6859efdf04472b08c2228", &std.fmt.bytesToHex(key, .lower));
    try testing.expectEqualStrings("AWS4-HMAC-SHA256 Credential=EXAMPLE/20250102/auto/s3/aws4_request, " ++
        "SignedHeaders=host;if-none-match;x-amz-content-sha256;x-amz-date;x-amz-security-token, " ++
        "Signature=a216292da9e44e253c14ed1c85326fedd70b4858b15b4b7f96114d6063452edb", signed.authorization);
}
