const workarounds = @import("../detail/workarounds.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const callback_contract = @import("../protocol/callback.zig");
const callable = @import("../meta/callable.zig");
const invocation = @import("../callbacks/invoke.zig");
const scheduling = @import("../detail/scheduled.zig");
pub fn Bulk(comptime S: type, comptime F: type) type {
    const Args = workarounds.TupleConcatTypeWorkaround(@Tuple(&.{usize}), S.Values);
    const Result = callback_contract.CheckedResult(F, Args, "bulk");
    if (callable.Payload(Result) != void) @compileError("bulk callback must return void or !void");
    return struct {
        sender: S,
        count: usize,
        callback: F,
        pub const Values = S.Values;
        pub const getCompletionScheduler = scheduling.ForwardScheduler(@This()).get;
        pub const __zigexec_sync_cleanup = !lifetime.cleanupMaySuspend(S, void);
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.topology, S));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const pass = behavior.ChannelOf(S, E, out);
            const from_value = switch (out) {
                .value => false,
                .err => @import("../meta.zig").canError(Result),
                .stopped => E == void or @FieldType(E, "stop_token") != tokens.NeverStopToken,
            };
            return if (from_value) behavior.Either(pass, behavior.ChannelOf(S, E, .value)) else pass;
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                count: usize,
                callback: F,
                receiver: receivers.Receiver(Values, R),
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
                pub fn setValue(self: *Op, outcome: anytype) void {
                    var values = outcome catch |err| return self.receiver.setValue(err);
                    for (0..self.count) |i| {
                        if (self.receiver.getEnv().stop_token.stopRequested()) {
                            ownership.discardOwned(&values);
                            return self.receiver.setStopped();
                        }
                        const result = invocation.invokeStored(&self.callback, .{i} ++ values);
                        if (comptime @typeInfo(@TypeOf(result)) == .error_union) {
                            result catch |err| {
                                ownership.discardOwned(&values);
                                return self.receiver.setValue(err);
                            };
                        }
                    }
                    self.receiver.setValue(values);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .count = self.count, .callback = self.callback, .receiver = .init(receiver) };
            receivers.connectChild(&out.child, self.sender, out);
        }
    };
}

/// Sequential bulk on the predecessor's completion thread. Use whenAll and
/// startsOn for parallel branches; bulk itself makes no parallelism guarantee.
pub fn bulk(sender: anytype, count: usize, callback: anytype) Bulk(@TypeOf(sender), @TypeOf(callback)) {
    return .{ .sender = sender, .count = count, .callback = callback };
}
