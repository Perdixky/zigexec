const ex = @import("zigexec");
test {
    _ = ex.whenAllWithVariant(.{ex.just(1)});
}
