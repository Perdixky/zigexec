const ex = @import("zigexec");

const Op = struct {
    pub fn deinit(_: *@This()) ex.JustError(.{}) {
        return ex.justError(ex.Values(.{}), error.Unhandled);
    }
};

test {
    var op: Op = .{};
    _ = try ex.execution.cleanup.cleanupOperation(&op).syncWait(.{});
}
