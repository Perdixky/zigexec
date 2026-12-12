//! Explicit resource-cleanup boundary. Runs child cleanup (and releases any
//! inner scope records) before completing the outer receiver, rejecting
//! borrowed results at compile time so views cannot escape their owners.
const traits = @import("../detail/completion_traits.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");

pub fn Retire(comptime S: type) type {
    if (@import("../execution/value_traits.zig").borrowsOperation(S.Values))
        @compileError("zigexec.retire: completion values must survive cleanup; consume borrowed views before retiring");
    return struct {
        sender: S,
        pub const Values = S.Values;
        pub const can_error = traits.canError(S);
        pub const one_shot = traits.isOneShot(S);
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const defers_cleanup = true;
                receiver: c.TypedReceiver(Values, R),
                child: c.ConnectedChild(S, *Op) = .{},
                result: c.Completion(Values) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = c.ConnectedChild(S, *Op).needs_cleanup;

                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    self.child.cleanup(continuation);
                }
                pub fn setValue(self: *Op, values: *const Values) void {
                    self.finish(.{ .value = values.* });
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.finish(.{ .err = err });
                }
                pub fn setStopped(self: *Op) void {
                    self.finish(.stopped);
                }
                fn finish(self: *Op, result: c.Completion(Values)) void {
                    self.result = result;
                    self.child.cleanup(c.CleanupContinuation.init(self, completeOuter));
                }
                fn completeOuter(self: *Op) void {
                    self.receiver.complete(&self.result);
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
