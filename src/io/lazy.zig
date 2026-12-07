const ex = @import("../root.zig");

/// A short, nonblocking setup syscall deferred to start.
pub fn Lazy(comptime Spec: type) type {
    return struct {
        spec: Spec,
        pub const Values = Spec.Values;
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                spec: Spec,
                receiver: ex.TypedReceiver(Values, R),
                values: Values = undefined,
                pub fn start(self: *@This()) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    self.values = self.spec.run() catch |err| return self.receiver.setError(err);
                    self.receiver.setValue(&self.values);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .spec = self.spec, .receiver = .init(receiver) };
        }
    };
}

pub fn make(spec: anytype) ex.Sender(Lazy(@TypeOf(spec))) {
    return ex.asSender(Lazy(@TypeOf(spec)){ .spec = spec });
}
