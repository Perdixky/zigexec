//! Finish child cleanup before delivering the moved result.
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const sender_contract = @import("../protocol/sender.zig");

pub fn Retire(comptime S: type) type {
    return struct {
        sender: S,
        pub const Values = S.Values;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.topology, S));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            var path = behavior.ChannelOf(S, E, out);
            if (out == .stopped and sender_contract.senderNeedsDiscard(S)) path = behavior.Either(path, behavior.Direct);
            return if (path.reachable and lifetime.cleanupMaySuspend(S, E)) behavior.SuspendPath(path) else path;
        }
        const Self = @This();

        fn transparent(comptime R: type) bool {
            // Keep the boundary checks in safety builds.
            return !@import("builtin").optimize.runtimeSafety() and !operation_contract.hasDeinit(operation_contract.OperationOf(S, R));
        }

        pub fn Operation(comptime R: type) type {
            if (transparent(R)) return operation_contract.OperationOf(S, R);
            return struct {
                pub const defers_cleanup = true;
                receiver: receivers.Receiver(Values, R),
                child: ChildOp = .{},
                retirement: lifetime.Cleanup(ChildOp, Op, completeOuter) = .{},
                result: if (synchronous) void else receivers.Receiver(Values, R).Pending = undefined,
                const Op = @This();
                const ChildOp = child_slots.RetiringChild(S, *Op);
                const synchronous = lifetime.DeinitResult(ChildOp) == void;
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    if (synchronous) {
                        if (result) |values| ownership.assertDetached(&values, &self.child.op) else |_| {}
                        lifetime.cleanupOperation(&self.child);
                        return self.receiver.setValue(result);
                    }
                    const values = result catch |err| return self.finish(.{ .err = .init(err) });
                    ownership.assertDetached(&values, &self.child.op);
                    self.finish(.{ .value = values });
                }
                pub fn setStopped(self: *Op) void {
                    if (synchronous) {
                        lifetime.cleanupOperation(&self.child);
                        return self.receiver.setStopped();
                    }
                    self.finish(.stopped);
                }
                fn finish(self: *Op, result: receivers.Receiver(Values, R).Pending) void {
                    self.result = result;
                    self.retirement.start(&self.child, self);
                }
                fn completeOuter(self: *Op) void {
                    self.result.deliver(self.receiver);
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            if (comptime transparent(@TypeOf(receiver))) return receivers.connectChild(out, self.sender, receiver);
            out.* = .{ .receiver = .init(receiver) };
            out.child.connect(self.sender, out);
        }
    };
}

pub fn retire(sender: anytype) Retire(@TypeOf(sender)) {
    return .{ .sender = sender };
}
