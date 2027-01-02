const ex = @import("zigexec");
const Sender = struct {
    pub const Values = ex.Values(.{});
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                const result: error{Unhandled}!Values = error.Unhandled;
                self.receiver.setValue(result);
            }
        };
    }
    pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};
test {
    var scope: ex.SimpleCountingScope = .{};
    try ex.spawn(ex.execution.sender.asSender(Sender{}).retire(), scope.getToken(), .{});
}
