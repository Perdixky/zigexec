const c = @import("../execution/protocol.zig");
const Connection = @import("../execution/connect.zig").Connection;
const RunLoop = @import("../schedulers/run_loop.zig").RunLoop;
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const Task = @import("../detail/task.zig").Task;

/// Drive a caller-thread run loop through completion and operation cleanup.
/// Supplies getStartScheduler when absent.
pub fn syncWait(sender: anytype, env: anytype) anyerror!?@TypeOf(sender).Values {
    const S = @TypeOf(sender);
    const Values = S.Values;
    if (comptime @import("../execution/borrowed_io_result.zig").contains(Values))
        @compileError("zigexec: take the I/O result into caller-owned storage in a continuation before syncWait");
    const E = @import("../execution/environment.zig").Normalize(@TypeOf(env));
    const Wait = struct {
        loop: RunLoop = .{},
        state: State,
        operation: Connection(S, *State) = undefined,

        const Self = @This();
        const State = struct {
            env: E,
            result: c.Completion(Values) = undefined,
            cleanup_task: Task = .{ .run = clean },
            pub fn getEnv(self: *@This()) E {
                return self.env;
            }
            fn complete(self: *@This(), result: c.Completion(Values)) void {
                self.result = result;
                const wait: *Self = @fieldParentPtr("state", self);
                wait.loop.getScheduler().submit(&self.cleanup_task) catch unreachable;
            }
            fn clean(task: *Task) void {
                const self: *@This() = @fieldParentPtr("cleanup_task", task);
                const wait: *Self = @fieldParentPtr("state", self);
                c.cleanupOperation(&wait.operation, Cleaned{ .loop = &wait.loop });
            }
            pub fn setValue(self: *@This(), values: *const Values) void {
                self.complete(.{ .value = values.* });
            }
            pub fn setError(self: *@This(), err: anyerror) void {
                self.complete(.{ .err = err });
            }
            pub fn setStopped(self: *@This()) void {
                self.complete(.stopped);
            }
        };
        const Cleaned = struct {
            loop: *RunLoop,
            pub fn run(self: @This()) void {
                self.loop.finish();
            }
        };
    };
    var wait: Wait = .{ .state = .{ .env = @import("../execution/environment.zig").normalize(env) } };
    const scheduler = wait.loop.getScheduler();
    if (wait.state.env.start_scheduler == null) wait.state.env.start_scheduler = StartScheduler.init(&scheduler);
    c.connectInto(&wait.operation, sender, &wait.state);
    wait.operation.start();
    wait.loop.run();
    return switch (wait.state.result) {
        .value => |values| values,
        .err => |err| err,
        .stopped => null,
    };
}
