const std = @import("std");
const behavior = @import("../protocol/completion_behavior.zig");
const receivers = @import("../execution/receiver.zig");

/// Query lazily, after connection to the final receiver's execution environment.
pub const ReadAllocator = struct {
    pub const __zigexec_sync_cleanup = true;
    pub const CompletionBehavior = struct {
        pub const timing: behavior.Timing = .synchronous;
        pub const affinity: behavior.Affinity = .same_thread;
        pub const __zigexec_tail = true;
        pub const stopped = .never;
    };
    pub const Values = @Tuple(&.{std.mem.Allocator});
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: receivers.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                const allocator = self.receiver.getEnv().getAllocator() catch |err| return self.receiver.setValue(err);
                self.receiver.setValue(Values{allocator});
            }
        };
    }
    pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};
