const ex = @import("zigexec");

const Op = struct {
    pub fn cleanup(_: *@This(), _: anytype) void {}
};

test {
    _ = ex.execution.cleanup.DeinitResult(Op);
}
