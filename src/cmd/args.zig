const std = @import("std");
const Args = @This();

remaining: []const [:0]const u8,

const Arg = struct {
    text: [:0]const u8,

    pub fn is(self: Arg, name: []const u8) bool {
        return std.mem.eql(u8, self.text, name);
    }

    pub fn setFlag(self: Arg, name: []const u8, target: *bool, enabled: bool) bool {
        if (!self.is(name)) return false;
        target.* = enabled;
        return true;
    }

    pub fn number(self: Arg, comptime T: type) !T {
        return std.fmt.parseInt(T, self.text, 10);
    }

    pub fn unsigned(self: Arg, comptime T: type) !T {
        return std.fmt.parseUnsigned(T, self.text, 10);
    }
};

pub fn next(self: *Args) ?Arg {
    if (self.remaining.len == 0) return null;
    const text = self.remaining[0];
    self.remaining = self.remaining[1..];
    return .{ .text = text };
}

pub fn value(self: *Args, policy: enum { any, nonempty, non_flag }) !Arg {
    const arg = self.next() orelse return error.MissingValue;
    if (policy != .any and arg.text.len == 0) return error.MissingValue;
    if (policy == .non_flag and std.mem.startsWith(u8, arg.text, "--")) return error.MissingValue;
    return arg;
}
