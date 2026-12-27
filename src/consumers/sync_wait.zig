const std = @import("std");
const c = @import("../execution/protocol.zig");
const Connection = @import("../execution/connect.zig").Connection;
const RunLoop = @import("../schedulers/run_loop.zig").RunLoop;
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const WaitBatch = @import("../sync/wait_queue.zig").Batch;

/// Drive a caller-thread run loop through completion and operation cleanup.
/// Supplies getStartScheduler when absent.
pub fn syncWait(sender: anytype, env: anytype) anyerror!?@TypeOf(sender).Values {
    const S = @TypeOf(sender);
    const Values = S.Values;
    if (comptime @import("../execution/borrowed_result.zig").contains(Values))
        @compileError("zigexec: take the I/O result into caller-owned storage in a continuation before syncWait");
    const E = @import("../execution/environment.zig").Normalize(@TypeOf(env));
    const synchronous = comptime @import("../meta.zig").getCompletionBehaviour(S, E).isSynchronous();
    const Wait = struct {
        loop: RunLoop = .{},
        state: State,
        operation: Connection(S, *State) = undefined,

        const Self = @This();
        const State = struct {
            pub const defers_cleanup = true;
            env: E,
            result: c.Completion(Values) = undefined,
            cleanup_task: Task = .{ .run = clean },
            submit_done: if (synchronous) void else std.atomic.Value(bool) = if (synchronous) {} else .init(false),
            env_read: if (synchronous) *bool else void,
            pub fn getEnv(self: *@This()) E {
                // The borrowed start scheduler can receive tasks even from
                // a sender that completes before start returns.
                if (synchronous) @atomicStore(bool, self.env_read, true, .monotonic);
                return self.env;
            }
            fn complete(self: *@This(), result: c.Completion(Values)) void {
                self.result = result;
                if (synchronous) return;
                const wait: *Self = @fieldParentPtr("state", self);
                wait.loop.getScheduler().submit(&self.cleanup_task) catch unreachable;
                self.submit_done.store(true, .release);
            }
            fn clean(task: *Task) void {
                const self: *@This() = @fieldParentPtr("cleanup_task", task);
                const wait: *Self = @fieldParentPtr("state", self);
                c.cleanupOperation(&wait.operation, Cleaned{ .loop = &wait.loop });
            }
            pub fn setValue(self: *@This(), result: anyerror!c.ValueRef(Values)) void {
                const values = result catch |err| return self.complete(.{ .err = err });
                self.complete(.{ .value = c.moveValue(values) });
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
    const saved_trampoline = Trampoline.suspendActive();
    defer Trampoline.restoreActive(saved_trampoline);
    const saved_batch = WaitBatch.suspendActive();
    defer WaitBatch.restoreActive(saved_batch);
    var env_read = false;
    var wait: Wait = .{ .state = .{
        .env = @import("../execution/environment.zig").normalize(env),
        .env_read = if (synchronous) &env_read else {},
    } };
    const scheduler = wait.loop.getScheduler();
    if (wait.state.env.start_scheduler == null) wait.state.env.start_scheduler = StartScheduler.init(&scheduler);
    var pending = sender;
    c.connectInto(&wait.operation, &pending, &wait.state);
    wait.operation.start();
    if (synchronous) {
        std.debug.assert(wait.operation.state.completed);
        // Concurrent environment reads have joined before start returned.
        if (@TypeOf(wait.operation).needs_cleanup or env_read) {
            scheduler.submit(&wait.state.cleanup_task) catch unreachable;
            wait.loop.run();
        }
    } else {
        wait.loop.run();
        var spins: u32 = 0;
        while (!wait.state.submit_done.load(.acquire)) {
            spins += 1;
            if (spins < 64) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
        }
    }
    return switch (wait.state.result) {
        .value => |values| values,
        .err => |err| err,
        .stopped => null,
    };
}
