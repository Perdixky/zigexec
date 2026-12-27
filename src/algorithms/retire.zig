//! Explicit resource-cleanup boundary. Runs child cleanup (and releases any
//! inner scope records) before completing the outer receiver, rejecting
//! borrowed results at compile time so views cannot escape their owners.
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");

pub fn Retire(comptime S: type) type {
    if (@import("../execution/value_traits.zig").borrowsOperation(S.Values))
        @compileError("zigexec.retire: completion values must survive cleanup; consume borrowed views before retiring");
    return struct {
        sender: S,
        pub const Values = S.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            return behaviour.getCompletionBehaviour(S, E).afterCleanup();
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const defers_cleanup = true;
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                child: c.RetiringChild(S, *Op) = .{},
                result: c.TypedReceiver(Values, R).Pending(false) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);

                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.finish(.{ .err = .init(err) });
                    @import("../execution/value_traits.zig").assertDetached(values, &self.child.op);
                    self.finish(.{ .value = c.moveValue(values) });
                }
                pub fn setStopped(self: *Op) void {
                    self.finish(.stopped);
                }
                fn finish(self: *Op, result: c.TypedReceiver(Values, R).Pending(false)) void {
                    self.result = result;
                    self.child.retire(c.CleanupContinuation.init(self, completeOuter));
                }
                fn completeOuter(self: *Op) void {
                    self.result.deliver(self.receiver);
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            out.child.connect(self.sender, out);
        }
    };
}

pub fn retire(sender: anytype) Retire(@TypeOf(sender)) {
    return .{ .sender = sender };
}
