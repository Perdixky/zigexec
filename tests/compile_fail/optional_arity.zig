const ex = @import("zigexec");

test {
    _ = ex.just(.{ 1, 2 }).stoppedAsOptional();
}
