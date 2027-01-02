const std = @import("std");
const ex = @import("zigexec");
const connections = ex.execution.connect;
const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
        return .{ .allocator = std.testing.allocator };
    }
    pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{bool})) void {}
    pub fn setStopped(_: *@This()) void {}
};
test "setValue with an incompatible tuple is rejected" {
    var receiver: Receiver = .{};
    var sender = ex.just(42);
    var unstarted: connections.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
    connections.connectInto(&unstarted, &sender, &receiver);
}
