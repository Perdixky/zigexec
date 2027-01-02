const ex = @import("zigexec");

const Op = struct {
    pub fn deinit(_: *@This()) !void {}
};

test {
    _ = ex.execution.cleanup.DeinitResult(Op);
}
