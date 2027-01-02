const ex = @import("zigexec");

const Spec = struct {
    pub const Values = ex.Values(.{});
    pub fn run(_: @This()) !Values {
        return .{};
    }
};

test {
    _ = ex.io.Worker.DetachedJob(Spec).Values;
}
