const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const lifetime = @import("cleanup.zig");
const receiver = @import("receiver.zig");

/// Eagerly connect at the final address.
/// Callers managing a connection manually should run `cleanupOperation` before
/// freeing or reusing storage if any sender in the graph owns async resources.
pub fn Connection(comptime S: type, comptime R: type) type {
    return struct {
        state: State,
        child: receiver.OperationOf(S, *State) = undefined,
        started: StartGuard = .{},
        const Self = @This();
        pub const deinit_kind = lifetime.deinitKind(receiver.OperationOf(S, *State));
        pub const needs_cleanup = deinit_kind != .none;

        /// After completion, or if never started. Asynchronous chains require
        /// cleanupOperation so the caller knows when storage can be reclaimed.
        pub fn deinit(self: *Self) void {
            if (deinit_kind == .async_cleanup)
                @compileError("zigexec.Connection.deinit: asynchronous cleanup requires cleanupOperation(&op, after)");
            self.cleanup(lifetime.CleanupContinuation.noop);
        }
        pub fn cleanup(self: *Self, continuation: anytype) void {
            lifetime.cleanupOperation(&self.child, continuation);
        }
        const State = struct {
            receiver: receiver.TypedReceiver(S.Values, R),
            completed: bool = false,
            pub fn getEnv(self: *@This()) receiver.EnvOf(R) {
                return self.receiver.getEnv();
            }
            fn complete(self: *@This()) void {
                std.debug.assert(!self.completed);
                self.completed = true;
            }
            pub fn setValue(self: *@This(), result: anytype) void {
                self.complete();
                if (std.debug.runtime_safety) {
                    const outcome: anyerror!@import("completion.zig").ValueRef(S.Values) = result;
                    if (outcome) |values| {
                        const op: *Self = @fieldParentPtr("state", self);
                        @import("value_traits.zig").assertDetached(values, &op.child);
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
            self.started.begin();
            self.child.start(); // Tail: even synchronous completion may destroy self.
        }
    };
}
/// Consume a mutable sender slot before handing its resources to the
/// operation. Without a custom move hook the slot becomes undefined.
pub fn connectInto(out: anytype, source: anytype, r: anytype) void {
    const ptr = @typeInfo(@TypeOf(source));
    if (ptr != .pointer or ptr.pointer.size != .one or ptr.pointer.attrs.@"const")
        @compileError("zigexec.connectInto: pass &sender pointing to a mutable sender variable");
    const checked: *Connection(ptr.pointer.child, @TypeOf(r)) = out;
    checked.* = .{ .state = .{ .receiver = .init(r) } };
    receiver.connectFrom(&checked.child, source, &checked.state);
}
pub fn start(operation: anytype) void {
    operation.start();
}
