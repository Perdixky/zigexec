const std = @import("std");
const raw = @import("sender.zig");

pub fn Poll(comptime Context: type) type {
    return @import("../root.zig").Sender(raw.Sender(Context, .poll));
}

/// Returns the kernel's readiness mask, including hangup and error bits.
pub fn readable(context: anytype, fd: i32) Poll(@TypeOf(context)) {
    return raw.make(.poll, context, .{ .poll = .{ .fd = fd, .events = std.os.linux.POLL.IN } });
}

pub fn writable(context: anytype, fd: i32) Poll(@TypeOf(context)) {
    return raw.make(.poll, context, .{ .poll = .{ .fd = fd, .events = std.os.linux.POLL.OUT } });
}
