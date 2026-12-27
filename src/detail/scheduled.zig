const StartGuard = @import("start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const Task = @import("task.zig").Task;

pub fn Schedule(comptime Scheduler: type) type {
    return fluent.Sender(Scheduled(Scheduler));
}

pub fn schedule(scheduler: anytype) Schedule(@TypeOf(scheduler)) {
    return fluent.asSender(Scheduled(@TypeOf(scheduler)){ .scheduler = scheduler });
}

pub fn Scheduled(comptime Scheduler: type) type {
    const submit_return = @typeInfo(@TypeOf(Scheduler.submit)).@"fn".return_type.?;
    const is_error_union = @typeInfo(submit_return) == .error_union;
    return struct {
        scheduler: Scheduler,
        pub const Values = @Tuple(&.{});
        // Even queue-backed schedulers can reject submit() inline.
        pub const completion_behaviour: @import("completion_behaviour.zig").CompletionBehaviour =
            if (Scheduler == @import("../schedulers/inline.zig").InlineScheduler)
                .inline_completion
            else if (Scheduler == @import("../schedulers/trampoline.zig").TrampolineScheduler)
                .{ .affinity = .same_thread }
            else
                .unknown;
        const Self = @This();
        pub fn getCompletionScheduler(self: Self) Scheduler {
            return self.scheduler;
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                scheduler: Scheduler,
                receiver: c.TypedReceiver(Values, R),
                task: Task = .{ .run = execute },
                started: StartGuard = .{},
                const Op = @This();
                pub fn start(self: *Op) void {
                    self.started.begin();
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
                        self.receiver.setValue(&.{});
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .scheduler = self.scheduler, .receiver = .init(receiver) };
        }
    };
}

/// Unwrap the fluent `Sender(Impl)` facade to its concrete implementation type.
fn unwrap(comptime S: type) type {
    if (@typeInfo(S) == .@"struct" and @hasDecl(S, "__zigexec_facade")) return S.Implementation;
    return S;
}

pub fn hasCompletionScheduler(comptime S: type) bool {
    const I = unwrap(S);
    if (@hasDecl(I, "__zigexec_known_scheduler")) return I.__zigexec_known_scheduler;
    if (@hasDecl(I, "getCompletionScheduler")) return true;
    if (@hasDecl(I, "forwards_value_scheduler") and I.forwards_value_scheduler)
        return hasCompletionScheduler(@FieldType(I, "sender"));
    return false;
}

/// The success scheduler is a property of the sender, not the environment
/// of the receiver. An adaptor must explicitly opt in to forwarding it.
pub fn CompletionScheduler(comptime S: type) type {
    const I = unwrap(S);
    if (@hasDecl(I, "getCompletionScheduler"))
        return @TypeOf(@as(I, undefined).getCompletionScheduler());
    if (@hasDecl(I, "forwards_value_scheduler") and I.forwards_value_scheduler)
        return CompletionScheduler(@FieldType(I, "sender"));
    @compileError("zigexec.getCompletionScheduler: unknown success scheduler; use schedule or continuesOn before onWith");
}

pub fn getCompletionScheduler(sender: anytype) CompletionScheduler(@TypeOf(sender)) {
    const S = @TypeOf(sender);
    const I = unwrap(S);
    const impl = if (S == I) sender else sender.inner;
    if (@hasDecl(I, "getCompletionScheduler")) return impl.getCompletionScheduler();
    return getCompletionScheduler(impl.sender);
}
