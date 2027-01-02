const behavior = @import("../protocol/completion_behavior.zig");
const environment = @import("../protocol/environment.zig");
const receivers = @import("../execution/receiver.zig");
pub const ReadEnv = struct {
    pub const __zigexec_sync_cleanup = true;
    pub const CompletionBehavior = struct {
        pub const timing: behavior.Timing = .synchronous;
        pub const affinity: behavior.Affinity = .same_thread;
        pub const __zigexec_tail = true;
        pub const stopped = .never;
        pub const err = .never;
    };
    pub const Values = @Tuple(&.{environment.Env});
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: receivers.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                self.receiver.setValue(Values{self.receiver.getEnv().toDynamic()});
            }
        };
    }
    pub fn connectInto(_: ReadEnv, out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};

pub fn readEnv() ReadEnv {
    return .{};
}
