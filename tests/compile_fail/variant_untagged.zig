const ex = @import("zigexec");

test {
    const Choice = union { item: ex.Just(.{i64}) };
    _ = ex.variantSender(Choice{ .item = ex.just(1) });
}
