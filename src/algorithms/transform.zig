const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const callback_contract = @import("../protocol/callback.zig");
const invocation = @import("../callbacks/invoke.zig");
const scheduling = @import("../detail/scheduled.zig");

pub fn Transform(comptime S: type, comptime F: type, comptime channel: behavior.Channel) type {
    const Args = switch (channel) {
        .value => S.Values,
        .err => @Tuple(&.{anyerror}),
        .stopped => @Tuple(&.{}),
    };
    const stage = switch (channel) {
        .value => "then",
        .err => "uponError",
        .stopped => "uponStopped",
    };
    const Result = callback_contract.CheckedResult(F, Args, stage);
    const fallible = @typeInfo(Result) == .error_union and @import("../meta.zig").canError(Result);
    const V = callback_contract.ReturnedValues(Result);
    if (channel != .value and V != S.Values)
        @compileError("recovery callback must return the sender's success type (or void for an empty tuple)");
    return struct {
        sender: S,
        callback: F,
        pub const Values = V;
        pub const getCompletionScheduler = if (channel == .value) scheduling.ForwardScheduler(@This()).get else null;
        pub const __zigexec_sync_cleanup = !lifetime.cleanupMaySuspend(S, void);
        pub const CompletionBehavior = if (channel == .value and !fallible)
            behavior.CompletionBehaviorOf(S)
        else
            behavior.Routes(Route, behavior.bind(behavior.topology, S));

        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const pass = if (out == channel) behavior.Never else behavior.ChannelOf(S, E, out);
            if (out == .value or (out == .err and fallible))
                return behavior.Either(pass, behavior.ChannelOf(S, E, channel));
            return pass;
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                callback: F,
                receiver: receivers.Receiver(V, R),
                child: ChildOp = undefined,
                const Op = @This();
                const ChildOp = operation_contract.ChildOf(S, *Op);
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;

                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn apply(self: *Op, args: anytype) void {
                    const result = invocation.invokeStored(&self.callback, args);
                    const value = if (comptime @typeInfo(@TypeOf(result)) == .error_union)
                        result catch |err| return self.receiver.setValue(err)
                    else
                        result;
                    self.receiver.setValue(invocation.resultValues(value));
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    if (channel == .stopped) return self.receiver.setValue(result);
                    const values = result catch |err| {
                        if (channel == .err) self.apply(.{err}) else self.receiver.setValue(err);
                        return;
                    };
                    if (channel == .value) self.apply(values) else self.receiver.setValue(values);
                }
                pub fn setStopped(self: *Op) void {
                    if (channel == .stopped) self.apply(.{}) else self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .callback = self.callback, .receiver = .init(receiver) };
            receivers.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn then(sender: anytype, callback: anytype) Transform(@TypeOf(sender), @TypeOf(callback), .value) {
    return .{ .sender = sender, .callback = callback };
}

pub fn uponError(sender: anytype, callback: anytype) Transform(@TypeOf(sender), @TypeOf(callback), .err) {
    return .{ .sender = sender, .callback = callback };
}

pub fn uponStopped(sender: anytype, callback: anytype) Transform(@TypeOf(sender), @TypeOf(callback), .stopped) {
    return .{ .sender = sender, .callback = callback };
}
