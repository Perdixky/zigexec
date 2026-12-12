const traits = @import("../detail/completion_traits.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");

pub const Channel = enum { value, err, stopped };

pub fn Let(comptime S: type, comptime F: type, comptime channel: Channel) type {
    const Args = switch (channel) {
        .value => S.Values,
        .err => @Tuple(&.{anyerror}),
        .stopped => @Tuple(&.{}),
    };
    const stage = switch (channel) {
        .value => "letValue",
        .err => "letError",
        .stopped => "letStopped",
    };
    const Next = c.Payload(c.CheckedResult(F, Args, stage));
    @import("../detail/diagnostics.zig").requireSender(Next, F, stage);
    const V = Next.Values;
    if (channel != .value and V != S.Values)
        @compileError("recovery sender must have the same Values tuple as the original sender");
    return struct {
        sender: S,
        callback: F,
        pub const Values = V;
        pub const can_error = (channel != .err and traits.canError(S)) or traits.fallible(c.CheckedResult(F, Args, stage)) or traits.canError(Next);
        pub const one_shot = traits.isOneShot(S);
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                callback: F,
                receiver: c.TypedReceiver(V, R),
                child: c.OperationOf(S, *Op) = undefined,
                next: c.ConnectedChild(Next, c.TypedReceiver(V, R)) = .{},
                cleanup_pair: c.PairCleanup(
                    c.ConnectedChild(Next, c.TypedReceiver(V, R)),
                    c.OperationOf(S, *Op),
                ) = .{},
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = @TypeOf(@as(Op, undefined).cleanup_pair).needs_cleanup;
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    self.cleanup_pair.run(self, "cleanup_pair", "next", "child", continuation);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn apply(self: *Op, args: anytype) void {
                    const result = c.invokeStored(&self.callback, args);
                    const sender = if (comptime @typeInfo(@TypeOf(result)) == .error_union)
                        result catch |err| return self.receiver.setError(err)
                    else
                        result;
                    self.next.connect(sender, self.receiver);
                    self.next.start();
                }
                pub fn setValue(self: *Op, values: *const S.Values) void {
                    if (channel == .value) self.apply(values.*) else self.receiver.setValue(values);
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    if (channel == .err) self.apply(.{err}) else self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    if (channel == .stopped) self.apply(.{}) else self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .callback = self.callback, .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn letError(sender: anytype, callback: anytype) Let(@TypeOf(sender), @TypeOf(callback), .err) {
    return .{ .sender = sender, .callback = callback };
}

pub fn letStopped(sender: anytype, callback: anytype) Let(@TypeOf(sender), @TypeOf(callback), .stopped) {
    return .{ .sender = sender, .callback = callback };
}
