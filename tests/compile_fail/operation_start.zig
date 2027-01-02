const ex = @import("zigexec");

const Invalid = struct {
    pub const Values = ex.Values(.{});
    pub fn Operation(comptime _: type) type {
        return struct {
            pub const start = true;
        };
    }
    pub fn connectInto(_: @This(), _: anytype, _: anytype) void {}
};

test {
    _ = ex.protocol.operation.OperationOf(Invalid, struct {});
}
