const std = @import("std");
const fluent = @import("../execution/sender.zig");
const raw = @import("sender.zig");

pub fn Poll(comptime Context: type) type {
    return fluent.Sender(raw.Sender(Context, .poll));
}

pub const Readable = Poll;
pub const Writable = Poll;

/// Returns the kernel's readiness mask, including hangup and error bits.
pub fn readable(context: anytype, fd: i32) Readable(@TypeOf(context)) {
    return raw.make(.poll, context, .{ .poll = .{ .fd = fd, .events = std.os.linux.POLL.IN } });
}

pub fn writable(context: anytype, fd: i32) Writable(@TypeOf(context)) {
    return raw.make(.poll, context, .{ .poll = .{ .fd = fd, .events = std.os.linux.POLL.OUT } });
}
