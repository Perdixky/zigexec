const ex = @import("zigexec");

test {
    const Sender = struct {
        pub const CompletionBehavior = .{ .timing = .synchronous };
    };
    _ = ex.protocol.completion_behavior.timing(Sender, ex.protocol.environment.Env);
}
