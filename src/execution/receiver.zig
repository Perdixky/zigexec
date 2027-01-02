const std = @import("std");
const contract = @import("../protocol/receiver.zig");
const operation = @import("../protocol/operation.zig");
const isFacade = @import("../protocol/sender.zig").isFacade;
const value_traits = @import("../protocol/ownership.zig");
const ownership = @import("ownership.zig");
const Completion = @import("../protocol/completion.zig").Completion;
const meta = @import("../meta.zig");

/// Statically dispatched receiver handle. Successful delivery transfers the
/// tuple to the receiver, which may destroy the producing operation inline.
pub fn Receiver(comptime Values: type, comptime R: type) type {
    return struct {
        pub const __zigexec_repeated = isRepeated(R);
        target: R,
        const Self = @This();
        pub fn init(target: R) Self {
            comptime contract.requireReceiver(Values, R);
            return .{ .target = target };
        }
        pub fn getEnv(self: Self) contract.EnvOf(R) {
            return self.target.getEnv();
        }
        /// Forward an existing error union unchanged. A plain success has
        /// error{} and an error keeps its precise set for generic receivers.
        pub inline fn setValue(self: Self, result: anytype) void {
            const Errors = meta.ErrorSet(@TypeOf(result));
            self.target.setValue(@as(Errors!Values, result));
        }
        /// A delayed error must reach the receiver with the same error set
        /// it had at the call site. Capture the forwarding function only on
        /// this path, so infallible senders never instantiate error delivery.
        pub const Failure = struct {
            err: anyerror,
            forward: *const fn (Self, anyerror) void,

            pub fn init(err: anytype) Failure {
                const Errors = @TypeOf(err);
                if (comptime !meta.canError(Errors)) unreachable;
                return .{ .err = err, .forward = struct {
                    fn send(receiver: Self, stored: anyerror) void {
                        receiver.setValue(@as(Errors, @errorCast(stored)));
                    }
                }.send };
            }

            pub fn deliver(self: Failure, receiver: Self) void {
                self.forward(receiver, self.err);
            }
        };

        /// A delayed completion always owns its payload.
        pub const Pending = union(enum) {
            value: Values,
            err: Failure,
            stopped,

            pub fn discardValue(self: *@This()) void {
                if (comptime value_traits.containsOwned(Values)) {
                    if (self.* == .value)
                        ownership.discardOwned(&self.value);
                }
            }

            pub fn deliver(self: @This(), receiver: Self) void {
                switch (self) {
                    .value => |v| receiver.setValue(v),
                    .err => |failure| failure.deliver(receiver),
                    .stopped => receiver.setStopped(),
                }
            }
        };

        pub fn setStopped(self: Self) void {
            comptime contract.requireStopped(R);
            self.target.setStopped();
        }
        pub fn complete(self: Self, result: Completion(Values)) void {
            switch (result) {
                .value => |v| self.setValue(v),
                .err => |e| self.setValue(e),
                .stopped => self.setStopped(),
            }
        }
    };
}

/// A child can connect long after its parent has started. Its own receiver
/// must reject completion during connect, before it can run any user code.
pub fn ChildReceiver(comptime Values: type, comptime R: type) type {
    return struct {
        const Self = @This();
        const Status = std.safety.ConfigurableState(
            enum { ready, started, completed, retired },
            .{ .stack_trace_frames = 0, .thread_safe = true },
            .{ .name = "child operation" },
        );
        pub const __zigexec_repeated = isRepeated(R);
        receiver: Receiver(Values, R),
        pinned: std.safety.Pinned = .unbound,
        status: Status = .init(.ready),

        pub fn getEnv(self: *const Self) contract.EnvOf(R) {
            if (!@import("cleanup.zig").inLifecycleHook()) self.status.assertOneOf(&.{ .ready, .started });
            return self.receiver.getEnv();
        }
        fn complete(self: *Self) void {
            self.status.assertEql(.started);
            self.status.transition(.completed);
        }
        pub fn setValue(self: *Self, result: anytype) void {
            self.complete();
            self.receiver.setValue(result);
        }
        pub fn setStopped(self: *Self) void {
            self.complete();
            self.receiver.setStopped();
        }
    };
}

/// Fixed child receivers forward this compile-time context. An operation
/// may share storage destructively only when it will not be restarted.
pub fn isRepeated(comptime R: type) bool {
    const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
    return @hasDecl(T, "__zigexec_repeated") and T.__zigexec_repeated;
}

/// Consume the original slot. The facade delegates to its implementation
/// without moving it twice. The implementation receives the owned value.
pub fn connectFrom(out: anytype, source: anytype, receiver: anytype) void {
    const S = @TypeOf(source.*);
    const checked: *operation.OperationOf(S, @TypeOf(receiver)) = out;
    if (comptime isFacade(S)) return source.connectInto(checked, receiver);
    connectRaw(checked, ownership.moveSlot(source), receiver);
}

/// An adaptor already owns its child by value. Forward plain temporaries
/// directly, materializing a mutable slot only for a custom move hook.
pub fn connectChild(out: anytype, sender: anytype, receiver: anytype) void {
    const S = @TypeOf(sender);
    if (comptime isFacade(S)) return connectChild(out, sender.inner, receiver);
    if (comptime value_traits.hasMove(S)) {
        var owned = sender;
        return connectRaw(out, ownership.moveSlot(&owned), receiver);
    }
    connectRaw(out, sender, receiver);
}

fn connectRaw(out: anytype, sender: anytype, target: anytype) void {
    const S = @TypeOf(sender);
    const R = @TypeOf(target);
    const Node = @TypeOf(out.*);
    if (comptime operation.isCheckedChild(Node)) {
        const checked: *operation.ChildOf(S, R) = out;
        // Initialize before entering user code. Even an inline completion
        // from connectInto must observe the initial ready state.
        checked.target = .{ .receiver = .init(target) };
        checked.target.pinned.bind();
        sender.connectInto(&checked.inner, &checked.target);
    } else if (comptime operation.isManaged(Node)) {
        const checked: *operation.OperationOf(S, R) = out;
        checked.target = target;
        sender.connectInto(&checked.inner, target);
    } else {
        // Transparent adaptors can delegate directly into their raw slot.
        const checked: *operation.RawType(operation.OperationOf(S, R)) = out;
        sender.connectInto(checked, target);
    }
}

pub fn StopCallbackFor(comptime R: type) type {
    const Token = @FieldType(contract.EnvOf(R), "stop_token");
    return if (Token == @import("../protocol/stop_token.zig").NeverStopToken) NoStopCallback else @import("../cancellation/stop.zig").StopCallback;
}
const NoStopCallback = struct {
    pub fn initIn(_: *@This(), _: anytype, _: *anyopaque, _: *const fn (*anyopaque) void) bool {
        return true;
    }
    pub fn init(_: *@This(), _: @import("../protocol/stop_token.zig").NeverStopToken, _: *anyopaque, _: *const fn (*anyopaque) void) void {}
    pub fn deinit(_: *@This()) void {}
};
