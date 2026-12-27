const behaviour = @import("../detail/completion_behaviour.zig");
const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");

/// Query lazily, after connection to the final receiver's execution environment.
pub const ReadAllocator = struct {
    pub const completion_behaviour: behaviour.CompletionBehaviour = .inline_completion;
    pub const Values = @Tuple(&.{std.mem.Allocator});
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: c.TypedReceiver(Values, R),
            output: Values = undefined,
            started: StartGuard = .{},
            pub fn start(self: *@This()) void {
                self.started.begin();
                const allocator = self.receiver.getEnv().getAllocator() catch |err| return self.receiver.setValue(err);
                self.output = .{allocator};
                self.receiver.setValue(&self.output);
            }
        };
    }
    pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};
