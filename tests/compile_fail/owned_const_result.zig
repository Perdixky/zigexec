const ex = @import("zigexec");
const Values = ex.Values(.{ex.net.BufferLease});
const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: anyerror!*const Values) void {}
    pub fn setStopped(_: *@This()) void {}
};

test {
    var receiver: Receiver = .{};
    _ = ex.TypedReceiver(Values, *Receiver).init(&receiver);
}
