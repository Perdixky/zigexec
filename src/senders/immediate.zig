const tuple = @import("../meta/tuple.zig");
const completions = @import("../protocol/completion.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
pub fn Immediate(comptime V: type) type {
    return ImmediateKind(V, null);
}
pub fn ImmediateKind(comptime V: type, comptime channel: ?enum { value, err, stopped }) type {
    const Storage = if (channel) |k| switch (k) {
        .value => V,
        .err => anyerror,
        .stopped => void,
    } else completions.Completion(V);
    const owns_value = @import("../protocol/ownership.zig").containsOwned(Storage);
    return struct {
        payload: Storage,
        pub const __zigexec_sync_cleanup = true;
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .synchronous;
            pub const affinity: behavior.Affinity = .same_thread;
            pub const __zigexec_tail = true;
            pub const value = if (channel == null or channel == .value) struct {} else .never;
            pub const err = if (channel == null or channel == .err) struct {} else .never;
            pub const stopped = if (channel == null or channel == .stopped or owns_value) struct {} else .never;
        };
        pub const Values = V;
        pub const discard = if (owns_value) release else null;
        const Self = @This();
        fn release(self: *Self) void {
            ownership.discardOwned(&self.payload);
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(V, R),
                payload: Storage,
                pending: if (owns_value) bool else void = if (owns_value) true else {},
                pub const deinit = if (owns_value) releasePending else null;
                fn releasePending(self: *@This()) void {
                    if (self.pending) {
                        self.pending = false;
                        ownership.discardOwned(&self.payload);
                    }
                }
                pub fn start(self: *@This()) void {
                    if (owns_value) {
                        if (!self.pending) return self.receiver.setStopped();
                        self.pending = false;
                    }
                    const payload = if (owns_value) ownership.moveValue(&self.payload) else self.payload;
                    if (channel) |k| switch (k) {
                        .value, .err => self.receiver.setValue(payload),
                        .stopped => self.receiver.setStopped(),
                    } else self.receiver.complete(payload);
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
