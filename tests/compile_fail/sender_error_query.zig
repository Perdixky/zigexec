const ex = @import("zigexec");

test "a sender type alone cannot describe the error set at delivery" {
    _ = ex.meta.canError(ex.JustError(.{}));
}
