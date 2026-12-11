const ex = @import("zigexec");

test "invalid scope association" {
    const BadAssoc = struct {};
    const BadToken = struct {
        pub fn tryAssociate(_: @This()) BadAssoc {
            return .{};
        }
        pub fn wrap(_: @This(), sender: anytype) @TypeOf(sender) {
            return sender;
        }
    };
    _ = ex.associate(ex.just(.{}), BadToken{});
}
