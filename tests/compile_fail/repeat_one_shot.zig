const ex = @import("zigexec");

test "repeat rejects one-shot associated sender" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    _ = ex.associate(ex.just(.{}), scope.getToken()).repeat();
}
