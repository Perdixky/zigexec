const ex = @import("zigexec");
const Receiver = struct {
    pub fn setValue(_: *@This(), _: anyerror!*const ex.Values(.{i64})) void {}
    pub fn setStopped(_: *@This()) void {}
};
test {
    var receiver: Receiver = .{};
    var sender = ex.just(42);
    var unstarted: ex.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
    ex.connectInto(&unstarted, &sender, &receiver);
}
