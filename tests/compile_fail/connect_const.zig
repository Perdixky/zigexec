const ex = @import("zigexec");
const connections = ex.execution.connect;

test {
    const sender = ex.just(.{});
    var op: connections.Connection(@TypeOf(sender), void) = undefined;
    connections.connectInto(&op, &sender, {});
}
