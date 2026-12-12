const ex = @import("zigexec");

test {
    var inner: ex.SimpleCountingScope = .{};
    var outer: ex.SimpleCountingScope = .{};
    const nested = ex.associate(ex.associate(ex.just(.{}), inner.getToken()), outer.getToken());
    _ = nested.clone();
}
