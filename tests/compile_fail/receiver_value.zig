const std = @import("std");
const ex = @import("zigexec");
const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.Env {
        return .{ .allocator = std.testing.allocator };
    }
    pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{bool})) void {}
    pub fn setStopped(_: *@This()) void {}
};
test "setValue with an incompatible tuple is rejected" {
    var receiver: Receiver = .{};
    var sender = ex.just(42);
    var unstarted: ex.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
    ex.connectInto(&unstarted, &sender, &receiver);
}
