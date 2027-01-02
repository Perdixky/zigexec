const ex = @import("zigexec");
const connections = ex.execution.connect;
const Receiver = struct {
    pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{i64})) void {}
    pub fn setStopped(_: *@This()) void {}
};
test {
    var receiver: Receiver = .{};
    var sender = ex.just(42);
    var unstarted: connections.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
    connections.connectInto(&unstarted, &sender, &receiver);
}
