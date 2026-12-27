//! Connect the child normally, then check cancellation just before start.
//! In-flight cancellation remains the child's responsibility.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;

pub fn Guard(comptime S: type) type {
    return struct {
        sender: S,
        pub const Values = S.Values;
        pub const forwards_value_scheduler = true;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            const child = behaviour.getCompletionBehaviour(S, E);
            if (E != void and @FieldType(E, "stop_token") == c.NeverStopToken) return child;
            return child.common(.inline_completion);
        }

        fn stoppable(comptime R: type) bool {
            return @FieldType(c.EnvOf(R), "stop_token") != c.NeverStopToken;
        }

        pub fn Operation(comptime R: type) type {
            const Child = c.OperationOf(S, R);
            if (!stoppable(R)) return Child;
            return struct {
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                child: Child = undefined,
                started: StartGuard = .{},

                pub fn start(self: *@This()) void {
                    self.started.begin();
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    self.child.start();
                }
            };
        }

        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            if (comptime !stoppable(@TypeOf(receiver))) return c.connectChild(out, self.sender, receiver);
            out.* = .{ .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, receiver);
        }
    };
}
