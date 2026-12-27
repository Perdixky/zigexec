const behaviour = @import("../detail/completion_behaviour.zig");
const workarounds = @import("../detail/workarounds.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
pub fn Bulk(comptime S: type, comptime F: type) type {
    const Args = workarounds.tupleConcatTypeWorkaround(@Tuple(&.{usize}), S.Values);
    if (c.Payload(c.CheckedResult(F, Args, "bulk")) != void) @compileError("bulk callback must return void or !void");
    return struct {
        sender: S,
        count: usize,
        callback: F,
        pub const Values = S.Values;
        pub const forwards_value_scheduler = true;
        pub const getCompletionBehaviour = behaviour.forward(S);
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"child"};
                count: usize,
                callback: F,
                receiver: c.TypedReceiver(Values, R),
                child: c.OperationOf(S, *Op) = undefined,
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
                pub fn setValue(self: *Op, outcome: anytype) void {
                    const values = outcome catch |err| return self.receiver.setValue(err);
                    for (0..self.count) |i| {
                        if (self.receiver.getEnv().stop_token.stopRequested()) {
                            c.discardOwned(values);
                            return self.receiver.setStopped();
                        }
                        const result = c.invokeStored(&self.callback, .{i} ++ values.*);
                        if (comptime @typeInfo(@TypeOf(result)) == .error_union) {
                            result catch |err| {
                                c.discardOwned(values);
                                return self.receiver.setValue(err);
                            };
                        }
                    }
                    self.receiver.setValue(values);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .count = self.count, .callback = self.callback, .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, out);
        }
    };
}

/// Sequential bulk on the predecessor's completion thread. Use whenAll and
/// startsOn for parallel branches; bulk itself makes no parallelism guarantee.
pub fn bulk(sender: anytype, count: usize, callback: anytype) Bulk(@TypeOf(sender), @TypeOf(callback)) {
    return .{ .sender = sender, .count = count, .callback = callback };
}
