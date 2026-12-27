const ex = @import("zigexec");
test {
    _ = ex.whenAll(.{ex.just(1)});
}
