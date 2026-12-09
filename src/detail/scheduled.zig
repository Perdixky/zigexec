const traits = @import("completion_traits.zig");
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
        pub const can_error = traits.fallible(submit_return);
        const Self = @This();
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
                            self.receiver.setError(err);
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
