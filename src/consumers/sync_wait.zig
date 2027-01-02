const std = @import("std");
const completions = @import("../protocol/completion.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const lifetime = @import("../execution/cleanup.zig");
const connections = @import("../execution/connect.zig");
const environment = @import("../protocol/environment.zig");
const RunLoop = @import("../schedulers/run_loop.zig").RunLoop;
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const WaitBatch = @import("../sync/wait_queue.zig").Batch;

/// Drive a caller-thread run loop through completion and operation cleanup.
/// Supplies getStartScheduler when absent.
pub fn syncWait(sender: anytype, env: anytype) anyerror!?@TypeOf(sender).Values {
    const normalized = environment.normalize(env);
    const T = @TypeOf(env);
    if (comptime !@hasField(T, "start_scheduler") or @FieldType(T, "start_scheduler") == @TypeOf(null))
        return waitFor(sender, normalized, true);
    if (comptime @typeInfo(@FieldType(T, "start_scheduler")) == .optional) {
        if (normalized.start_scheduler == null) return waitFor(sender, normalized, true);
    }
    return waitFor(sender, normalized, false);
}

fn waitFor(sender: anytype, env: anytype, comptime supply_loop: bool) anyerror!?@TypeOf(sender).Values {
    const S = @TypeOf(sender);
    const Values = S.Values;
    const E = if (supply_loop) environment.WithScheduler(@TypeOf(env), RunLoop.Scheduler) else @TypeOf(env);
    const synchronous = comptime behavior.timing(S, E) == .synchronous;
    // Only this thread drives the private loop. A same-thread submission
    // has already returned when the queued cleanup task begins.
    const handoff = comptime !synchronous and behavior.affinity(S, E) != .same_thread;
    const Wait = struct {
        loop: RunLoop = .{},
        state: State,
        operation: connections.Connection(S, *State) = undefined,
        retirement: lifetime.Cleanup(connections.Connection(S, *State), Self, cleaned) = .{},

        const Self = @This();
        const State = struct {
            pub const defers_cleanup = true;
            env: E,
            result: completions.Completion(Values) = undefined,
            cleanup_task: Task = .{ .run = clean },
            submit_done: if (handoff) std.atomic.Value(bool) else void = if (handoff) .init(false) else {},
            env_read: if (synchronous) *bool else void,
            pub fn getEnv(self: *@This()) E {
                // The borrowed start scheduler can receive tasks even from
                // a sender that completes before start returns.
                if (synchronous) @atomicStore(bool, self.env_read, true, .monotonic);
                return self.env;
            }
            fn complete(self: *@This(), result: completions.Completion(Values)) void {
                self.result = result;
                if (synchronous) return;
                const wait: *Self = @fieldParentPtr("state", self);
                wait.loop.getScheduler().submit(&self.cleanup_task) catch unreachable;
                if (handoff) self.submit_done.store(true, .release);
            }
            fn clean(task: *Task) void {
                const self: *@This() = @fieldParentPtr("cleanup_task", task);
                const wait: *Self = @fieldParentPtr("state", self);
                wait.retirement.start(&wait.operation, wait);
            }
            pub fn setValue(self: *@This(), result: anyerror!Values) void {
                const values = result catch |err| return self.complete(.{ .err = err });
                self.complete(.{ .value = values });
            }
            pub fn setStopped(self: *@This()) void {
                self.complete(.stopped);
            }
        };
        fn cleaned(self: *Self) void {
            self.loop.finish();
        }
    };
    const saved_trampoline = Trampoline.suspendActive();
    defer Trampoline.restoreActive(saved_trampoline);
    const saved_batch = WaitBatch.suspendActive();
    defer WaitBatch.restoreActive(saved_batch);
    var env_read = false;
    var wait: Wait = .{ .state = .{
        .env = undefined,
        .env_read = if (synchronous) &env_read else {},
    } };
    const scheduler = wait.loop.getScheduler();
    wait.state.env = if (supply_loop) env.withStartScheduler(scheduler) else env;
    var pending = sender;
    connections.connectInto(&wait.operation, &pending, &wait.state);
    wait.operation.start();
    if (synchronous) {
        wait.operation.state.status.assertEql(.completed);
        // Concurrent environment reads have joined before start returned.
        if (operation_contract.hasDeinit(@TypeOf(wait.operation)) or env_read) {
            scheduler.submit(&wait.state.cleanup_task) catch unreachable;
            wait.loop.run();
        }
    } else {
        wait.loop.run();
        var spins: u32 = 0;
        while (handoff and !wait.state.submit_done.load(.acquire)) {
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
