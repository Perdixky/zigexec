//! Inspect optimized IR for a transparent by-value handoff of a slice.
//! The receiver consumes the runtime value so the call cannot disappear.
const ex = @import("zigexec");
const Values = ex.Values(.{[]const u8});
const Result = error{Failed}!Values;
const Target = struct {
    length: usize,
    pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
        return .{};
    }
    pub noinline fn setValue(self: *@This(), result: Result) void {
        self.length = if (result) |values| values[0].len else |_| 0;
    }
};
export fn forward(target: *Target, result: *const Result) void {
    const receiver = ex.execution.receiver.Receiver(Values, *Target).init(target);
    receiver.setValue(result.*);
}
