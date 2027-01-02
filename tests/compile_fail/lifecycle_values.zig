const ex = @import("zigexec");

const Op = struct {
    pub fn reset(_: *@This()) ex.Just(.{u32}) {
        return ex.just(@as(u32, 1));
    }
};

test {
    _ = ex.execution.cleanup.ResetResult(Op);
}
