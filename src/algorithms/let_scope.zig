//! Bind an already-constructed sender as the successor of an input sender.
//! The successor does not consume predecessor values, and the predecessor's
//! successful values are discarded after the successor is selected.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;

pub fn Scope(comptime S: type, comptime Body: type) type {
    return struct {
        sender: S,
        body: Body,
        pub const Values = Body.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            return behaviour.chain(&.{ S, Body }, E);
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{ "next", "child" };
                deinit_state: c.DeinitStorage(.{ c.OperationOf(Body, c.TypedReceiver(Body.Values, R)), c.OperationOf(S, *Op) }) = .{},
                receiver: c.TypedReceiver(Body.Values, R),
                child: c.OperationOf(S, *Op) = undefined,
                next: c.OperationOf(Body, c.TypedReceiver(Body.Values, R)) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);

                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    c.discardOwned(values);
                    self.next.start();
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, out);
            c.connectChild(&out.next, self.body, out.receiver);
        }
    };
}
