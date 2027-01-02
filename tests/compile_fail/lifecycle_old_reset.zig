const ex = @import("zigexec");

const Op = struct {
    pub fn reset(_: *@This(), _: anytype) void {}
};

test {
    _ = ex.execution.cleanup.ResetResult(Op);
}
