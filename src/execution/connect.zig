const std = @import("std");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("cleanup.zig");
const receiver = @import("receiver.zig");

/// Eagerly connect at the final address.
/// Manual callers must finish cleanupOperation (including any returned
/// sender) before freeing or reusing the connection's storage.
pub fn Connection(comptime S: type, comptime R: type) type {
    return struct {
        pinned: std.safety.Pinned = .unbound,
        state: State,
        child: Child = undefined,
        const Self = @This();
        const Child = operation_contract.OperationOf(S, *State);

        /// A sender result must be driven to completion before reclaiming storage.
        pub const deinit = if (operation_contract.hasDeinit(Child)) release else null;
        fn release(self: *Self) lifetime.DeinitResult(Child) {
            self.__zigexec_retire();
            return lifetime.cleanupOperation(&self.child);
        }
        // The generic cleanup path also checks connections without a hook.
        pub fn __zigexec_retire(self: *Self) void {
            self.pinned.assertUnchanged();
            self.state.status.assertOneOf(&.{ .ready, .completed });
            self.state.status.transition(.retired);
        }
        const State = struct {
            // A connection starts once. Internal repeat rounds use their own
            // operation hooks and never restart this connection.
            const Status = std.safety.ConfigurableState(
                enum { ready, started, completed, retired },
                .{ .stack_trace_frames = 0, .thread_safe = true },
                .{ .name = "connection" },
            );
            receiver: receiver.Receiver(S.Values, R),
            status: Status = .init(.ready),
            pub fn getEnv(self: *@This()) receiver_contract.EnvOf(R) {
                if (!lifetime.inLifecycleHook()) self.status.assertOneOf(&.{ .ready, .started });
                return self.receiver.getEnv();
            }
            fn complete(self: *@This()) void {
                const op: *Self = @fieldParentPtr("state", self);
                op.pinned.assertUnchanged();
                self.status.assertEql(.started);
                self.status.transition(.completed);
            }
            pub fn setValue(self: *@This(), result: anytype) void {
                self.complete();
                if (comptime @import("builtin").optimize.runtimeSafety()) {
                    if (@as(anyerror!S.Values, result)) |values| {
                        const op: *Self = @fieldParentPtr("state", self);
                        @import("ownership.zig").assertDetached(&values, &op.child);
                    } else |_| {}
                }
                self.receiver.setValue(result);
            }
            pub fn setStopped(self: *@This()) void {
                self.complete();
                self.receiver.setStopped();
            }
        };
        pub fn start(self: *Self) void {
            self.pinned.assertUnchanged();
            self.state.status.assertEql(.ready);
            self.state.status.transition(.started);
            self.child.start(); // Tail: even synchronous completion may destroy self.
        }
    };
}
/// Consume a mutable sender slot before handing its resources to the
/// operation. Without a custom move hook the slot becomes undefined.
pub fn connectInto(out: anytype, source: anytype, r: anytype) void {
    const S = @import("../protocol/sender.zig").Source(@TypeOf(source));
    const checked: *Connection(S, @TypeOf(r)) = out;
    checked.* = .{ .state = .{ .receiver = .init(r) } };
    checked.pinned.bind();
    receiver.connectFrom(&checked.child, source, &checked.state);
}
pub fn start(operation: anytype) void {
    operation.start();
}
