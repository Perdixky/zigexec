const ex = @import("zigexec");

test {
    const Sender = struct {
        pub const CompletionBehavior = struct {
            pub const err = .synchronous;
        };
    };
    _ = ex.protocol.completion_behavior.ChannelOf(Sender, ex.protocol.environment.Env, .err);
}
