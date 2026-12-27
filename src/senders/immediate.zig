const behaviour = @import("../detail/completion_behaviour.zig");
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
    const owns_value = @import("../execution/value_traits.zig").containsOwned(Storage);
    return struct {
        payload: Storage,
        pub const completion_behaviour: behaviour.CompletionBehaviour = .inline_completion;
        pub const Values = V;
        pub const needs_discard = owns_value;
        const Self = @This();
        pub fn discard(self: *Self) void {
            c.discardOwned(&self.payload);
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: c.TypedReceiver(V, R),
                payload: Storage,
                started: StartGuard = .{},
                pending: if (owns_value) bool else void = if (owns_value) true else {},
                pub const needs_cleanup = owns_value;
                pub fn deinit(self: *@This()) void {
                    if (owns_value and self.pending) {
                        self.pending = false;
                        c.discardOwned(&self.payload);
                    }
                }
                pub fn start(self: *@This()) void {
                    self.started.begin();
                    if (owns_value) {
                        if (!self.pending) return self.receiver.setStopped();
                        self.pending = false;
                    }
                    if (channel) |k| switch (k) {
                        .value => self.receiver.setValue(&self.payload),
                        .err => self.receiver.setValue(self.payload),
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
