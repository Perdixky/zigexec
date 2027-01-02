const ex = @import("zigexec");

const Invalid = struct {
    pub const Values = ex.Values(.{bool});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                self.receiver.setValue(Values{true});
            }
            pub fn reset(_: @This()) void {}
        };
    }
    pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};

test "reset must receive a pointer to the connected operation" {
    _ = try ex.execution.sender.asSender(Invalid{}).repeatUntil().syncWait(.{});
}
