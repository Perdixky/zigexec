const ex = @import("zigexec");

const Legacy = struct {
    pub const Values = ex.Values(.{});

    pub fn Operation(comptime R: type) type {
        _ = R;
        return void;
    }

    pub fn connect(_: @This(), receiver: anytype) Operation(@TypeOf(receiver)) {}
};

test {
    _ = ex.just(.{}).letValue(Legacy{}, .{});
}
