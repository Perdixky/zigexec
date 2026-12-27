const ex = @import("zigexec");

test {
    _ = ex.parallel(ex.InlineScheduler{}, 0);
}
