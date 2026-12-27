const behaviour = @import("../detail/completion_behaviour.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const protocol = @import("../execution/protocol.zig");

pub fn StartsOn(comptime Scheduler: type, comptime S: type) type {
    const is_pointer = @typeInfo(Scheduler) == .pointer;
    const SchedulerContainer = if (is_pointer) @typeInfo(Scheduler).pointer.child else Scheduler;
    const Scheduled = @typeInfo(@TypeOf(SchedulerContainer.schedule)).@"fn".return_type orelse @TypeOf(@as(Scheduler, undefined).schedule());
    const has_submit = switch (@typeInfo(SchedulerContainer)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(SchedulerContainer, "submit"),
        else => false,
    };
    return struct {
        scheduler: Scheduler,
        sender: S,
        pub const Values = S.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            return behaviour.chain(&.{ Scheduled, S }, E);
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{ "child", "scheduled" };
                deinit_state: protocol.DeinitStorage(.{ protocol.OperationOf(S, if (has_submit) ChildReceiver else protocol.TypedReceiver(Values, R)), protocol.OperationOf(Scheduled, *Op) }) = .{},
                scheduler: if (has_submit) Scheduler else void = if (has_submit) undefined else {},
                receiver: protocol.TypedReceiver(Values, R),
                scheduled: protocol.OperationOf(Scheduled, *Op) = undefined,
                child: protocol.OperationOf(S, if (has_submit) ChildReceiver else protocol.TypedReceiver(Values, R)) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = protocol.isRepeated(R);
                const ChildReceiver = struct {
                    pub const __zigexec_repeated = protocol.isRepeated(R);
                    op: *Op,
                    pub fn getEnv(self: @This()) protocol.EnvOf(R) {
                        var env = self.op.receiver.getEnv();
                        env.start_scheduler = StartScheduler.init(if (comptime is_pointer) self.op.scheduler else &self.op.scheduler);
                        return env;
                    }
                    pub fn setValue(self: @This(), result: anytype) void {
                        self.op.receiver.setValue(result);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.receiver.setStopped();
                    }
                };
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.scheduled.start();
                }
                pub fn getEnv(self: *Op) protocol.EnvOf(R) {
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
            protocol.connectChild(&out.scheduled, self.scheduler.schedule(), out);
            protocol.connectChild(&out.child, self.sender, if (has_submit) Operation(@TypeOf(r)).ChildReceiver{ .op = out } else out.receiver);
        }
    };
}
pub fn startsOn(scheduler: anytype, sender: anytype) StartsOn(@TypeOf(scheduler), @TypeOf(sender)) {
    return .{ .scheduler = scheduler, .sender = sender };
}
