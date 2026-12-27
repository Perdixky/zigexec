const ex = @import("zigexec");

test {
    const sender = ex.just(.{});
    var op: ex.Connection(@TypeOf(sender), void) = undefined;
    ex.connectInto(&op, &sender, {});
}
