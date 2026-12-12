const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const receiver = @import("receiver.zig");
const CompletionRef = @import("completion.zig").CompletionRef;

/// Eagerly connect at the final address.
/// Callers managing a connection manually should run `cleanupOperation` before
/// freeing or reusing storage if any sender in the graph owns async resources.
pub fn Connection(comptime S: type, comptime R: type) type {
    return struct {
        state: State,
        child: receiver.OperationOf(S, *State) = undefined,
        started: StartGuard = .{},
        const Self = @This();
        pub const needs_cleanup = @import("cleanup.zig").needsCleanup(receiver.OperationOf(S, *State));
        pub fn cleanup(self: *Self, continuation: anytype) void {
            @import("cleanup.zig").cleanupOperation(&self.child, continuation);
        }
        const State = struct {
            receiver: receiver.TypedReceiver(S.Values, R),
            completed: bool = false,
            pub fn getEnv(self: *@This()) receiver.EnvOf(R) {
                return self.receiver.getEnv();
            }
            fn complete(self: *@This(), result: CompletionRef(S.Values)) void {
                std.debug.assert(!self.completed);
                self.completed = true;
                self.receiver.completeRef(result);
            }
            pub fn setValue(self: *@This(), values: *const S.Values) void {
                self.complete(.{ .value = values });
            }
            pub fn setError(self: *@This(), err: anyerror) void {
                self.complete(.{ .err = err });
            }
            pub fn setStopped(self: *@This()) void {
                self.complete(.stopped);
            }
        };
        pub fn start(self: *Self) void {
            self.started.begin();
            self.child.start(); // Tail: even synchronous completion may destroy self.
        }
    };
}
pub fn connectInto(out: anytype, s: anytype, r: anytype) void {
    const checked: *Connection(@TypeOf(s), @TypeOf(r)) = out;
    checked.* = .{ .state = .{ .receiver = .init(r) } };
    receiver.connectChild(&out.child, s, &out.state);
}
pub fn start(operation: anytype) void {
    operation.start();
}
