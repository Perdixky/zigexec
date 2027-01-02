const scheduler_contract = @import("../protocol/scheduler.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const tokens = @import("../protocol/stop_token.zig");
const receivers = @import("../execution/receiver.zig");
const fluent = @import("../execution/sender.zig");
const Task = @import("task.zig").Task;

pub fn Schedule(comptime Scheduler: type) type {
    return fluent.Sender(Scheduled(Scheduler));
}

pub fn schedule(scheduler: anytype) Schedule(@TypeOf(scheduler)) {
    return fluent.asSender(Scheduled(@TypeOf(scheduler)){ .scheduler = scheduler });
}

pub fn Scheduled(comptime Scheduler: type) type {
    const submit_return = scheduler_contract.SubmitResult(Scheduler);
    const is_error_union = @typeInfo(submit_return) == .error_union;
    return struct {
        scheduler: Scheduler,
        pub const Values = @Tuple(&.{});
        pub const __zigexec_sync_cleanup = true;
        pub const CompletionBehavior = struct {
            const Base = if (@typeInfo(Scheduler) == .pointer) @typeInfo(Scheduler).pointer.child else Scheduler;
            const immediate = Base == @import("../schedulers/inline.zig").InlineScheduler;
            pub const timing: behavior.Timing = if (immediate) .synchronous else if (@hasDecl(Base, "submit_timing")) Base.submit_timing else .unknown;
            pub const affinity: behavior.Affinity = if (immediate or Base == @import("../schedulers/trampoline.zig").TrampolineScheduler) .same_thread else .unknown;
            pub const __zigexec_tail = immediate;

            // Only submit can fail. Cancellation is observed by the accepted task.
            pub const err = if (@import("../meta.zig").canError(submit_return)) struct {
                pub const timing: behavior.Timing = .synchronous;
                pub const affinity: behavior.Affinity = .same_thread;
                pub const __zigexec_tail = true;
            } else .never;
            pub const stopped = struct {
                pub fn reachable(comptime E: type) bool {
                    return E == void or @FieldType(E, "stop_token") != tokens.NeverStopToken;
                }
            };
        };
        const Self = @This();
        pub fn getCompletionScheduler(self: Self) Scheduler {
            return self.scheduler;
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                scheduler: Scheduler,
                receiver: receivers.Receiver(Values, R),
                task: Task = .{ .run = execute },
                const Op = @This();
                pub fn start(self: *Op) void {
                    if (comptime is_error_union) {
                        self.scheduler.submit(&self.task) catch |err| {
                            self.receiver.setValue(err);
                        };
                    } else {
                        self.scheduler.submit(&self.task);
                    }
                }
                fn execute(task: *Task) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    if (self.receiver.getEnv().stop_token.stopRequested())
                        self.receiver.setStopped()
                    else
                        self.receiver.setValue(.{});
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .scheduler = self.scheduler, .receiver = .init(receiver) };
        }
    };
}

pub fn getCompletionScheduler(sender: anytype) scheduler_contract.CompletionScheduler(@TypeOf(sender)) {
    const S = @TypeOf(sender);
    const I = @import("../protocol/sender.zig").Implementation(S);
    const impl = if (S == I) sender else sender.inner;
    return impl.getCompletionScheduler();
}

/// Forward only when the child has a success scheduler.
pub fn ForwardScheduler(comptime Parent: type) type {
    const Child = @FieldType(Parent, "sender");
    return struct {
        pub const get = if (scheduler_contract.hasCompletionScheduler(Child)) forward else null;
        fn forward(self: Parent) scheduler_contract.CompletionScheduler(Child) {
            return getCompletionScheduler(self.sender);
        }
    };
}
