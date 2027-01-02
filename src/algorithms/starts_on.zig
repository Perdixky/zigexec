const StartScheduler = @import("../schedulers/start_scheduler.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const scheduler_contract = @import("../protocol/scheduler.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");

pub fn StartsOn(comptime Scheduler: type, comptime S: type) type {
    const Scheduled = scheduler_contract.ScheduleOf(Scheduler);
    const has_submit = scheduler_contract.hasSubmit(Scheduler);
    return struct {
        scheduler: Scheduler,
        sender: S,
        pub const Values = S.Values;
        pub const CompletionBehavior = behavior.Routes(Route, topology);
        fn Inner(comptime E: type) type {
            return if (has_submit) environment.WithScheduler(E, StartScheduler.Handle(Scheduler)) else E;
        }
        fn topology(comptime E: type) behavior.Topology {
            return if (behavior.topology(Scheduled, E) == .dynamic) .dynamic else behavior.topology(S, Inner(E));
        }
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const next = behavior.Follow(behavior.ChannelOf(Scheduled, E, .value), behavior.ChannelOf(S, Inner(E), out));
            if (out == .value) return next;
            return behavior.Either(behavior.ChannelOf(Scheduled, E, out), next);
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                scheduler: if (has_submit) Scheduler else void = if (has_submit) undefined else {},
                receiver: receivers.Receiver(Values, R),
                scheduled: ScheduledOp = undefined,
                child: ChildOp = undefined,
                const Op = @This();
                const ChildOp = operation_contract.ChildOf(S, if (has_submit) ChildReceiver else receivers.Receiver(Values, R));
                const ScheduledOp = operation_contract.ChildOf(Scheduled, *Op);
                const Parts = @Tuple(&.{ *ChildOp, *ScheduledOp });
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = if (operation_contract.hasDeinit(ChildOp) or operation_contract.hasDeinit(ScheduledOp)) releaseChildren else null;
                pub const reset = if (operation_contract.hasReset(ChildOp) or operation_contract.hasReset(ScheduledOp)) resetChildren else null;
                fn releaseChildren(self: *Op) lifetime.DeinitAllResult(Parts) {
                    return lifetime.cleanupOperations(.{ &self.child, &self.scheduled });
                }
                fn resetChildren(self: *Op) lifetime.ResetAllResult(Parts) {
                    return lifetime.resetOperations(.{ &self.child, &self.scheduled });
                }

                const ChildReceiver = struct {
                    pub const __zigexec_repeated = receivers.isRepeated(R);
                    op: *Op,
                    pub fn getEnv(self: @This()) Inner(receiver_contract.EnvOf(R)) {
                        return self.op.receiver.getEnv().withStartScheduler(StartScheduler.capture(&self.op.scheduler));
                    }
                    pub fn setValue(self: @This(), result: anytype) void {
                        self.op.receiver.setValue(result);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.receiver.setStopped();
                    }
                };
                pub fn start(self: *Op) void {
                    self.scheduled.start();
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    _ = result catch |err| return self.receiver.setValue(err);
                    self.child.start();
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, r: anytype) void {
            out.* = .{
                .scheduler = if (has_submit) self.scheduler else {},
                .receiver = .init(r),
            };
            receivers.connectChild(&out.scheduled, self.scheduler.schedule(), out);
            receivers.connectChild(&out.child, self.sender, if (has_submit) Operation(@TypeOf(r)).ChildReceiver{ .op = out } else out.receiver);
        }
    };
}
pub fn startsOn(scheduler: anytype, sender: anytype) StartsOn(@TypeOf(scheduler), @TypeOf(sender)) {
    return .{ .scheduler = scheduler, .sender = sender };
}
