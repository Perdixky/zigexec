const ex = @import("zigexec");

test {
    const Choice = union(enum) { item: ex.Just(.{i64}), invalid: bool };
    _ = ex.variantSender(Choice{ .item = ex.just(1) });
}
