const std = @import("std");
const linux = std.os.linux;

pub fn forkWithPipe(pipe: [2]linux.fd_t) !linux.pid_t {
    const parent = linux.getpid();
    const rc = linux.fork();
    if (rc == 0) {
        _ = linux.close(pipe[0]);
        if (linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or
            linux.getppid() != parent) linux.exit(3);
        return 0;
    }

    _ = linux.close(pipe[1]);
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    return @intCast(rc);
}

pub fn reap(pid: linux.pid_t) !u32 {
    var status: i32 = undefined;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        if (rc != pid) return error.WaitFailed;
        return @bitCast(status);
    }
}

pub fn expectNone() !void {
    var status: i32 = undefined;
    try std.testing.expectEqual(linux.E.CHILD, linux.errno(linux.waitpid(-1, &status, linux.W.NOHANG)));
}
