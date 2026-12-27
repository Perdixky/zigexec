//! Connect-time return hop. Both on and affine snapshot the enclosing
//! scheduler before startsOn changes the child's environment.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const Transfer = @import("continues_on.zig").Transfer;

pub fn ReturnToStart(comptime S: type, comptime shield: bool) type {
    const Back = Transfer(S, StartScheduler, shield);
    return struct {
        sender: S,
        pub const Values = S.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            return behaviour.getCompletionBehaviour(Back, E).common(.inline_completion);
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                child: c.ConnectedChild(Back, R) = .{},
                const Op = @This();
                pub fn start(self: *Op) void {
                    if (!self.child.isConnected()) return self.receiver.setValue(error.MissingStartScheduler);
                    self.child.start();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            const scheduler = receiver.getEnv().getStartScheduler() catch {
                var rejected = self.sender;
                c.discardSender(&rejected);
                return;
            };
            out.child.connect(.{ .sender = self.sender, .scheduler = scheduler }, receiver);
        }
    };
}
