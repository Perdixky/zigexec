const tuple = @import("../detail/tuple.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
pub fn Immediate(comptime V: type) type {
    return ImmediateKind(V, null);
}
pub fn ImmediateKind(comptime V: type, comptime channel: ?enum { value, err, stopped }) type {
    const Storage = if (channel) |k| switch (k) {
        .value => V,
        .err => anyerror,
        .stopped => void,
    } else c.Completion(V);
    return struct {
        payload: Storage,
        pub const Values = V;
        pub const can_error = channel == null or channel == .err;
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: c.TypedReceiver(V, R),
                payload: Storage,
                started: StartGuard = .{},
                pub fn start(self: *@This()) void {
                    self.started.begin();
                    if (channel) |k| switch (k) {
                        .value => self.receiver.setValue(&self.payload),
                        .err => self.receiver.setError(self.payload),
                        .stopped => self.receiver.setStopped(),
                    } else self.receiver.complete(&self.payload);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .payload = self.payload };
        }
    };
}

pub fn just(values: anytype) ImmediateKind(tuple.ValueTuple(@TypeOf(values)), .value) {
    var result: tuple.ValueTuple(@TypeOf(values)) = undefined;
    if (comptime tuple.isTuple(@TypeOf(values))) {
        inline for (values, 0..) |v, i| result[i] = v;
    } else result[0] = values;
    return .{ .payload = result };
}

/// Explicit success tuple type keeps recovery and composition statically typed.
pub fn justError(comptime Values: type, err: anyerror) ImmediateKind(Values, .err) {
    return .{ .payload = err };
}

pub fn justStopped(comptime Values: type) ImmediateKind(Values, .stopped) {
    return .{ .payload = {} };
}
