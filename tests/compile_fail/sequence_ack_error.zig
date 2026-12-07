const ex = @import("zigexec");
test {
    const R = struct {
        pub fn setNext(_: @This(), _: ex.Just(.{})) ex.JustError(.{}) {
            unreachable;
        }
    };
    _ = @sizeOf(ex.seq.Subscription(ex.Just(.{}), R));
}
