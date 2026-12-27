const ex = @import("zigexec");

test {
    _ = ex.sequence(.{ .a = ex.just(1), .b = ex.just(2) });
}
