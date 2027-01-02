const ex = @import("zigexec");
const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: ex.Values(.{})) void {}
    pub fn setStopped(_: *@This()) void {}
};
test {
    var receiver: Receiver = .{};
    _ = ex.execution.receiver.Receiver(ex.Values(.{}), *Receiver).init(&receiver);
}
