//! Connect the child normally, then check cancellation just before start.
//! In-flight cancellation remains the child's responsibility.
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const scheduling = @import("../detail/scheduled.zig");

pub fn Guard(comptime S: type) type {
    return struct {
        sender: S,
        pub const Values = S.Values;
        pub const getCompletionScheduler = scheduling.ForwardScheduler(@This()).get;
        pub const __zigexec_sync_cleanup = !lifetime.cleanupMaySuspend(S, void);
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.topology, S));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const path = behavior.ChannelOf(S, E, out);
            if (out == .stopped and (E == void or @FieldType(E, "stop_token") != tokens.NeverStopToken)) return behavior.Either(path, behavior.Direct);
            return path;
        }

        fn stoppable(comptime R: type) bool {
            return @FieldType(receiver_contract.EnvOf(R), "stop_token") != tokens.NeverStopToken;
        }

        pub fn Operation(comptime R: type) type {
            if (!stoppable(R)) return operation_contract.OperationOf(S, R);
            const Child = operation_contract.ChildOf(S, R);
            return struct {
                receiver: receivers.Receiver(Values, R),
                child: Child = undefined,
                pub const deinit = lifetime.ForwardChild(@This()).deinit;
                pub const reset = lifetime.ForwardChild(@This()).reset;

                pub fn start(self: *@This()) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    self.child.start();
                }
            };
        }

        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            if (comptime !stoppable(@TypeOf(receiver))) return receivers.connectChild(out, self.sender, receiver);
            out.* = .{ .receiver = .init(receiver) };
            receivers.connectChild(&out.child, self.sender, receiver);
        }
    };
}
