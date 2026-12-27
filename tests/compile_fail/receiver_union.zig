const ex = @import("zigexec");
const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: *const ex.Values(.{})) void {}
    pub fn setStopped(_: *@This()) void {}
};
test {
    var receiver: Receiver = .{};
    _ = ex.TypedReceiver(ex.Values(.{}), *Receiver).init(&receiver);
}
