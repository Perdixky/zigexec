//! Connect-time return hop. Both on and affine snapshot the enclosing
//! scheduler before startsOn changes the child's environment.
const behavior = @import("../protocol/completion_behavior.zig");
const environment = @import("../protocol/environment.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const Transfer = @import("continues_on.zig").Transfer;

pub fn ReturnToStart(comptime S: type, comptime shield: bool) type {
    return struct {
        sender: S,
        pub const Values = S.Values;
        fn Back(comptime E: type) type {
            return Transfer(S, environment.StartSchedulerOf(E), shield, true);
        }
        pub const CompletionBehavior = behavior.Routes(Route, topology);
        fn topology(comptime E: type) behavior.Topology {
            return behavior.topology(Back(E), E);
        }
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            if (shield and behavior.preservesContext(S, E)) return behavior.ChannelOf(S, E, out);
            const path = behavior.ChannelOf(Back(E), E, out);
            return if (out == .err) behavior.Either(path, behavior.Direct) else path;
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            if (shield and behavior.preservesContext(S, receiver_contract.EnvOf(R))) return operation_contract.OperationOf(S, R);
            return struct {
                receiver: receivers.Receiver(Values, R),
                child: ChildOp = .{},
                const Op = @This();
                const ChildOp = child_slots.ConnectedChild(Back(receiver_contract.EnvOf(R)), R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;

                pub fn start(self: *Op) void {
                    if (!self.child.isConnected()) return self.receiver.setValue(error.MissingStartScheduler);
                    self.child.start();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            if (comptime shield and behavior.preservesContext(S, receiver_contract.EnvOf(@TypeOf(receiver))))
                return receivers.connectChild(out, self.sender, receiver);
            out.* = .{ .receiver = .init(receiver) };
            const scheduler = receiver.getEnv().getStartScheduler() catch {
                var rejected = self.sender;
                lifetime.discardSender(&rejected);
                return;
            };
            out.child.connect(.{ .sender = self.sender, .scheduler = scheduler }, receiver);
        }
    };
}
