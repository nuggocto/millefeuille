const std = @import("std");
const mf = @import("millefeuille");
const LabNode = @import("lab_node.zig");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const mib = 1024 * 1024;
const export_size = 4 * mib;
const trim_size = 512 * 1024;
const default_node = "./zig-out/bin/millefeuille-node";
const usage =
    \\Usage: millefeuille-nbd-interop [PATH_TO_MILLEFEUILLE_NODE]
    \\Run as an ordinary user with nbdinfo, nbdcopy and fio (NBD engine) on PATH.
    \\The node path defaults to ./zig-out/bin/millefeuille-node.
    \\
;

var interrupted = std.atomic.Value(u8).init(0);

fn onSignal(signal: linux.SIG) callconv(.c) void {
    interrupted.store(if (signal == .INT) 130 else 143, .monotonic);
}

fn checkSignal() !void {
    if (interrupted.load(.monotonic) != 0) return error.Interrupted;
}

fn verifyInfo(allocator: Allocator, json: []const u8) !void {
    const Export = struct {
        @"export-name": []const u8,
        @"export-size": u64,
        can_flush: bool,
        can_fua: bool,
        can_trim: bool,
        block_size_minimum: u32,
        block_size_preferred: u32,
        block_size_maximum: u32,
    };
    const parsed = try std.json.parseFromSlice(struct { exports: [1]Export }, allocator, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const export_info = parsed.value.exports[0];
    if (export_info.@"export-name".len != 0 or export_info.@"export-size" != export_size) return error.WrongExport;
    if (!export_info.can_flush or !export_info.can_fua or !export_info.can_trim) return error.MissingCapability;
    if (export_info.block_size_minimum != 4096 or export_info.block_size_preferred != 4096 or
        export_info.block_size_maximum != 262144) return error.WrongBlockLimits;
}

const Job = enum { sequential, random, @"random-restart", trimwrite, randtrim };

fn verifyFio(allocator: Allocator, json: []const u8, job: Job) !void {
    const Counters = struct { io_bytes: u64 };
    const Result = struct {
        jobname: []const u8,
        @"error": u32,
        read: ?Counters = null,
        trim: ?Counters = null,
    };
    const parsed = try std.json.parseFromSlice(struct { jobs: [1]Result }, allocator, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const result = parsed.value.jobs[0];
    if (!std.mem.eql(u8, result.jobname, @tagName(job))) return error.WrongJob;
    if (result.@"error" != 0) return error.FioJobFailed;

    const expected: u64 = switch (job) {
        .trimwrite, .randtrim => trim_size,
        else => 2 * mib,
    };
    const counters = (if (job == .randtrim) result.trim else result.read) orelse return error.MissingCounters;
    if (counters.io_bytes != expected) return error.WrongByteCount;
}

fn verifyTrim(before: []const u8, after: []const u8) !void {
    if (before.len != export_size or after.len != export_size) return error.WrongImageSize;

    for (0..trim_size / mf.types.block_size) |index| {
        const offset = index * mf.types.block_size;
        if (std.mem.allEqual(u8, before[offset..][0..mf.types.block_size], 0)) return error.EmptyTrimTarget;
    }

    if (!std.mem.allEqual(u8, after[0..trim_size], 0)) return error.TrimFailed;
    if (!std.mem.eql(u8, before[trim_size..], after[trim_size..])) return error.ChangedSuffix;
}

fn compareImages(expected: []const u8, actual: []const u8) !void {
    var a: [Sha256.digest_length]u8 = undefined;
    var b: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(expected, &a, .{});
    Sha256.hash(actual, &b, .{});

    if (!std.mem.eql(u8, &a, &b) or !std.mem.eql(u8, expected, actual)) return error.ImageMismatch;
    std.debug.print("restart SHA-256: {x}\n", .{&b});
}

const Harness = struct {
    io: Io,
    allocator: Allocator,
    server: LabNode,
    uri: []const u8,
    input: []const u8,
    output: []const u8,
    fio_log: []const u8,

    fn restart(self: *Harness) !void {
        try self.server.stop();
        try self.server.start(&.{});
    }

    fn command(self: *const Harness, argv: []const []const u8) ![]u8 {
        try checkSignal();
        const result = std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(mib),
            .stderr_limit = .limited(mib),
        }) catch |err| {
            std.debug.print("cannot run {s} ({t})\n", .{ argv[0], err });
            return err;
        };
        defer self.allocator.free(result.stderr);
        errdefer self.allocator.free(result.stdout);

        try checkSignal();
        if (!result.term.success()) {
            std.debug.print("{s} {s} {f}\n{s}{s}\n", .{
                argv[0], argv[1], result.term, result.stderr, result.stdout,
            });
            return error.ToolFailed;
        }
        return result.stdout;
    }

    fn checkTools(self: *const Harness) !void {
        const cwd = Io.Dir.cwd();
        const stat = cwd.statFile(self.io, self.server.node, .{}) catch return error.MissingNode;
        if (stat.kind != .file) return error.MissingNode;
        cwd.access(self.io, self.server.node, .{ .execute = true }) catch return error.MissingNode;

        for ([_][]const u8{ "nbdinfo", "nbdcopy" }) |tool| {
            self.allocator.free(try self.command(&.{ tool, "--version" }));
        }

        const engines = try self.command(&.{ "fio", "--enghelp" });
        defer self.allocator.free(engines);
        var names = std.mem.tokenizeAny(u8, engines, " \t\r\n");
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, "nbd")) return;
        }
        return error.FioMissingNbdEngine;
    }

    fn checkExport(self: *const Harness, missing_uri: []const u8) !void {
        const info = try self.command(&.{ "nbdinfo", "--json", self.uri });
        defer self.allocator.free(info);
        try verifyInfo(self.allocator, info);

        const missing = try std.process.run(self.allocator, self.io, .{ .argv = &.{ "nbdinfo", "--size", missing_uri } });
        defer self.allocator.free(missing.stdout);
        defer self.allocator.free(missing.stderr);
        if (missing.term != .exited or missing.term.exited == 0) return error.ExpectedUnknownExport;

        std.debug.print("nbdinfo: export and capabilities verified\n", .{});
    }

    fn copyOut(self: *const Harness) ![]u8 {
        self.allocator.free(try self.command(&.{ "nbdcopy", "--request-size=262144", self.uri, self.output }));
        const image = try Io.Dir.cwd().readFileAlloc(self.io, self.output, self.allocator, .limited(export_size + 1));
        errdefer self.allocator.free(image);
        try Io.Dir.cwd().deleteFile(self.io, self.output);
        if (image.len != export_size) return error.WrongImageSize;
        return image;
    }

    fn roundTrip(self: *Harness) !void {
        const pattern = try self.allocator.alloc(u8, export_size);
        defer self.allocator.free(pattern);
        for (pattern[0..mib], 0..) |*byte, i| byte.* = @intCast(i % 255 + 1);
        @memset(pattern[mib..], 0);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.input, .data = pattern[0..mib] });

        self.allocator.free(try self.command(&.{ "nbdcopy", "--request-size=262144", "--flush", self.input, self.uri }));
        try self.restart();
        const image = try self.copyOut();
        defer self.allocator.free(image);
        try compareImages(pattern, image);
    }

    fn fio(self: *const Harness, comptime job: Job) !void {
        const verify = [_][]const u8{ "--verify=crc32c", "--do_verify=1", "--verify_fatal=1" };
        const random = [_][]const u8{ "--rw=randwrite", "--size=2M", "--io_size=2M", "--sync=1", "--randseed=202" } ++ verify;
        const sync = [_][]const u8{ "--fsync=32", "--end_fsync=1" };
        const options = switch (job) {
            .sequential => [_][]const u8{ "--rw=write", "--size=2M", "--randseed=101" } ++ sync ++ verify,
            .random => random ++ sync,
            .@"random-restart" => random ++ [_][]const u8{"--verify_only=1"},
            .trimwrite => [_][]const u8{ "--rw=trimwrite", "--size=512k", "--end_fsync=1", "--randseed=303" } ++ verify,
            .randtrim => [_][]const u8{ "--rw=randtrim", "--size=512k", "--randseed=404" },
        };

        var buffer: [160]u8 = undefined;
        const uri = try std.fmt.bufPrint(&buffer, "--uri={s}", .{self.uri});
        var output_buffer: [128]u8 = undefined;
        const output = try std.fmt.bufPrint(&output_buffer, "--output={s}", .{self.fio_log});
        const args = [_][]const u8{
            "fio",
            "--name=" ++ @tagName(job),
            "--ioengine=nbd",
            uri,
            "--bs=4k",
            "--blockalign=4k",
            "--verify_state_save=0",
            "--eta=never",
            "--output-format=json",
            output,
        } ++ options;

        const response = self.command(&args) catch |err| {
            if (Io.Dir.cwd().readFileAlloc(self.io, self.fio_log, self.allocator, .limited(mib))) |log| {
                defer self.allocator.free(log);
                std.debug.print("{s}\n", .{log});
            } else |_| {}
            return err;
        };
        self.allocator.free(response);

        const json = try Io.Dir.cwd().readFileAlloc(self.io, self.fio_log, self.allocator, .limited(mib));
        defer self.allocator.free(json);
        try Io.Dir.cwd().deleteFile(self.io, self.fio_log);
        verifyFio(self.allocator, json, job) catch |err| {
            std.debug.print("fio {t}: {t}\n{s}\n", .{ job, err, json });
            return err;
        };
        std.debug.print("fio: {t} passed\n", .{job});
    }

    fn randomWrites(self: *Harness) !void {
        try self.fio(.random);
        const before = try self.copyOut();
        defer self.allocator.free(before);

        try self.restart();
        const after = try self.copyOut();
        defer self.allocator.free(after);
        try compareImages(before, after);
        try self.fio(.@"random-restart");
    }

    fn trim(self: *Harness) !void {
        try self.fio(.trimwrite);
        const before = try self.copyOut();
        defer self.allocator.free(before);
        try self.fio(.randtrim);

        {
            var client = try mf.Nbd.TestClient.connect(self.server.socket, 3);
            defer client.close();
            try client.info(7, "", export_size);
            try client.request(3, 0, 0, 0);
            try client.result(0);
            try client.request(2, 0, 0, 0);
        }

        try self.restart();
        const after = try self.copyOut();
        defer self.allocator.free(after);
        try verifyTrim(before, after);
    }
};

fn run(init: std.process.Init, node: []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    const work = try std.fmt.allocPrint(arena, "/tmp/millefeuille-interop-{x}", .{nonce});
    const socket = try std.fmt.allocPrint(arena, "{s}/nbd.sock", .{work});
    const scheme = "nbd+unix:/" ++ "/" ++ "/";
    const missing_uri = try std.fmt.allocPrint(arena, scheme ++ "missing?socket={s}", .{socket});

    var harness: Harness = .{
        .io = io,
        .allocator = init.gpa,
        .server = .{
            .io = io,
            .interrupted = &interrupted,
            .node = node,
            .lab = try std.fmt.allocPrint(arena, "{s}/lab", .{work}),
            .binary = try std.fmt.allocPrint(arena, "{s}/node.sock", .{work}),
            .socket = socket,
        },
        .uri = try std.fmt.allocPrint(arena, scheme ++ "?socket={s}", .{socket}),
        .input = try std.fmt.allocPrint(arena, "{s}/input", .{work}),
        .output = try std.fmt.allocPrint(arena, "{s}/output", .{work}),
        .fio_log = try std.fmt.allocPrint(arena, "{s}/fio.json", .{work}),
    };
    try harness.checkTools();

    try Io.Dir.createDirAbsolute(io, work, .fromMode(0o700));
    defer Io.Dir.cwd().deleteTree(io, work) catch |err| std.debug.print("cannot remove {s} ({t})\n", .{ work, err });
    try Io.Dir.createDirAbsolute(io, harness.server.lab, .fromMode(0o700));
    defer harness.server.stop() catch |err| std.debug.print("node cleanup failed ({t})\n", .{err});

    try harness.server.start(&.{ "--init", "--blocks", "1024", "--segment-bytes", "1048576", "--capacity-bytes", "33554432" });
    try harness.checkExport(missing_uri);
    try harness.roundTrip();
    try harness.fio(.sequential);
    try harness.randomWrites();
    try harness.trim();
    try harness.server.stop();
    std.debug.print("randtrim: zeroes and untouched suffix verified after restart\n", .{});
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        try Io.File.stdout().writeStreamingAll(init.io, usage);
        return if (args.len > 2) 2 else 0;
    }

    const action: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);

    const node = if (args.len == 2) args[1] else default_node;
    run(init, node) catch |err| {
        const signal_status = interrupted.load(.monotonic);
        if (signal_status != 0) return signal_status;
        switch (err) {
            error.MissingNode => std.debug.print("missing executable: {s}\n", .{node}),
            error.FioMissingNbdEngine => std.debug.print("fio was built without the NBD engine\n", .{}),
            else => std.debug.print("nbd-interop: {t}\n", .{err}),
        }
        return 1;
    };
    return interrupted.load(.monotonic);
}

const testing = std.testing;

test "nbdinfo requires the default export, negotiated limits and capabilities" {
    const fields =
        \\{"exports":[{"export-name":"","export-size":4194304,"can_flush":true,"can_fua":true,
        \\"block_size_minimum":4096,"block_size_preferred":4096,"extra":"ignored",
    ;
    try verifyInfo(testing.allocator, fields ++
        \\"can_trim":true,"block_size_maximum":262144}]}
    );
    try testing.expectError(error.MissingCapability, verifyInfo(testing.allocator, fields ++
        \\"can_trim":false,"block_size_maximum":262144}]}
    ));
    try testing.expectError(error.WrongBlockLimits, verifyInfo(testing.allocator, fields ++
        \\"can_trim":true,"block_size_maximum":4096}]}
    ));
}

test "fio checks the requested job, error and exact verified or trimmed bytes" {
    const sequential =
        \\{"jobs":[{"jobname":"sequential","error":0,"read":{"io_bytes":2097152}}]}
    ;
    try verifyFio(testing.allocator, sequential, .sequential);
    try testing.expectError(error.WrongJob, verifyFio(testing.allocator, sequential, .random));
    try testing.expectError(error.FioJobFailed, verifyFio(testing.allocator,
        \\{"jobs":[{"jobname":"random","error":5,"read":{"io_bytes":2097152}}]}
    , .random));
    try testing.expectError(error.WrongByteCount, verifyFio(testing.allocator,
        \\{"jobs":[{"jobname":"trimwrite","error":0,"read":{"io_bytes":524287},"trim":{"io_bytes":524288}}]}
    , .trimwrite));
    try verifyFio(testing.allocator,
        \\{"jobs":[{"jobname":"randtrim","error":0,"read":{"io_bytes":0},"trim":{"io_bytes":524288}}]}
    , .randtrim);
}

test "trim clears every populated target block and preserves the exact suffix" {
    const before = try testing.allocator.alloc(u8, export_size);
    defer testing.allocator.free(before);
    @memset(before, 7);
    const after = try testing.allocator.dupe(u8, before);
    defer testing.allocator.free(after);
    @memset(after[0..trim_size], 0);
    try verifyTrim(before, after);

    try testing.expectError(error.WrongImageSize, verifyTrim(before, after[0 .. export_size - 1]));
    after[trim_size] = 0;
    try testing.expectError(error.ChangedSuffix, verifyTrim(before, after));
    after[trim_size] = 7;

    after[trim_size - 1] = 1;
    try testing.expectError(error.TrimFailed, verifyTrim(before, after));
    after[trim_size - 1] = 0;
    @memset(before[mf.types.block_size .. 2 * mf.types.block_size], 0);
    try testing.expectError(error.EmptyTrimTarget, verifyTrim(before, after));
}
