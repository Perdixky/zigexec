const ex = @import("zigexec");

test {
    _ = ex.sequence(.{ ex.just(.{}), true });
}
