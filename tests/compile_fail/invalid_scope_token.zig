const ex = @import("zigexec");

test "invalid scope token" {
    const BadToken = struct {};
    _ = ex.associate(ex.just(.{}), BadToken{});
}
