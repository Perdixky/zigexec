const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;

test {
    const Sender = struct {
        pub const CompletionBehavior = struct {
            timing: behavior.Timing = .synchronous,
        };
    };
    _ = behavior.timing(Sender, ex.protocol.environment.Env);
}
