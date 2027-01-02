const ex = @import("zigexec");

const Op = struct {
    pub fn deinitAsync(_: *@This(), _: anytype) void {}
};

test {
    _ = ex.execution.cleanup.DeinitResult(Op);
}
