const behaviour = @import("../detail/completion_behaviour.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
pub fn ContinuesOn(comptime S: type, comptime Scheduler: type) type {
    return Transfer(S, Scheduler, false);
}

pub fn Transfer(comptime S: type, comptime Scheduler: type, comptime shield: bool) type {
    const ScheduledSender = @TypeOf(@as(Scheduler, undefined).schedule());
    return struct {
        sender: S,
        scheduler: Scheduler,
        pub const Values = S.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            const source = behaviour.getCompletionBehaviour(S, E);
            return source.followedBy(behaviour.getCompletionBehaviour(ScheduledSender, if (shield) c.UnstoppableEnv else E));
        }
        const Self = @This();
        pub fn getCompletionScheduler(self: Self) Scheduler {
            return self.scheduler;
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{ "transfer", "child" };
                deinit_state: c.DeinitStorage(.{ c.OperationOf(ScheduledSender, TransferReceiver), c.OperationOf(S, *Op) }) = .{},
                receiver: c.TypedReceiver(Values, R),
                child: c.OperationOf(S, *Op) = undefined,
                transfer: c.OperationOf(ScheduledSender, TransferReceiver) = undefined,
                result: c.TypedReceiver(Values, R).Pending(true) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                const TransferReceiver = struct {
                    pub const __zigexec_repeated = c.isRepeated(R);
                    op: *Op,
                    pub fn getEnv(self: @This()) if (shield) c.UnstoppableEnv else c.EnvOf(R) {
                        // Upstream can finish on a different resource. The outer
                        // start scheduler describes the child, not this hop (LWG 4658).
                        var env = self.op.receiver.getEnv();
                        env.start_scheduler = null;
                        return if (shield) env.withStopToken(c.NeverStopToken{}) else env;
                    }
                    pub fn setValue(self: @This(), outcome: anytype) void {
                        _ = outcome catch |e| {
                            self.op.result.discardValue();
                            self.op.receiver.setValue(e);
                            return;
                        };
                        self.op.result.deliver(self.op.receiver);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.result.discardValue();
                        self.op.receiver.setStopped();
                    }
                };
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn forward(self: *Op, result: c.TypedReceiver(Values, R).Pending(true)) void {
                    self.result = result;
                    self.transfer.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.forward(.{ .err = .init(err) });
                    self.forward(.{ .value = values });
                }
                pub fn setStopped(self: *Op) void {
                    self.forward(.stopped);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, out);
            c.connectChild(&out.transfer, self.scheduler.schedule(), Operation(@TypeOf(receiver)).TransferReceiver{ .op = out });
        }
    };
}

pub fn continuesOn(sender: anytype, scheduler: anytype) ContinuesOn(@TypeOf(sender), @TypeOf(scheduler)) {
    return .{ .sender = sender, .scheduler = scheduler };
}
