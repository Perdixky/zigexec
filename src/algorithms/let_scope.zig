//! Bind an already-constructed sender as the successor of an input sender.
//! The successor does not consume predecessor values, and the predecessor's
//! successful values are discarded after the successor is selected.
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");

pub fn Scope(comptime S: type, comptime Body: type) type {
    return struct {
        sender: S,
        body: Body,
        pub const Values = Body.Values;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.Topology.combine, &.{ S, Body }));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const next = behavior.Follow(behavior.ChannelOf(S, E, .value), behavior.ChannelOf(Body, E, out));
            if (out == .value) return next;
            return behavior.Either(behavior.ChannelOf(S, E, out), next);
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Body.Values, R),
                child: ChildOp = undefined,
                next: NextOp = undefined,
                const Op = @This();
                const NextOp = operation_contract.ChildOf(Body, receivers.Receiver(Body.Values, R));
                const ChildOp = operation_contract.ChildOf(S, *Op);
                const Parts = @Tuple(&.{ *NextOp, *ChildOp });
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = if (operation_contract.hasDeinit(NextOp) or operation_contract.hasDeinit(ChildOp)) releaseChildren else null;
                pub const reset = if (operation_contract.hasReset(NextOp) or operation_contract.hasReset(ChildOp)) resetChildren else null;
                fn releaseChildren(self: *Op) lifetime.DeinitAllResult(Parts) {
                    return lifetime.cleanupOperations(.{ &self.next, &self.child });
                }
                fn resetChildren(self: *Op) lifetime.ResetAllResult(Parts) {
                    return lifetime.resetOperations(.{ &self.next, &self.child });
                }

                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    var values = result catch |err| return self.receiver.setValue(err);
                    ownership.discardOwned(&values);
                    self.next.start();
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            receivers.connectChild(&out.child, self.sender, out);
            receivers.connectChild(&out.next, self.body, out.receiver);
        }
    };
}
