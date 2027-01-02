//! Allocation-free, thread-affine trampoline shared by all sender types.
//! Nested submissions run inline within the outermost scheduler's limits, then
//! enter a FIFO drained before that outermost submit returns. This is not an
//! event loop: an infinite synchronous repeat can monopolize the calling thread.
const check_submissions = @import("builtin").optimize.runtimeSafety();
const Task = @import("../detail/task.zig").Task;
const scheduled = @import("../detail/scheduled.zig");

threadlocal var current: ?*State = null;

pub const Suspended = ?*State;

const State = struct {
    scheduler: TrampolineScheduler,
    origin: usize,
    depth: usize = 1,
    tasks: @import("../detail/fifo.zig").Fifo(Task, "link") = .{},

    fn drain(self: *State) void {
        while (self.tasks.pop()) |task| {
            // Detach before execution: a callback can resubmit or destroy task.
            self.depth = 1;
            self.origin = @intFromPtr(&task);
            task.run(task);
        }
    }
};

pub const TrampolineScheduler = struct {
    max_depth: usize = 16,
    max_stack_bytes: usize = 4096,

    /// Counts this thread's submit() calls in safety-checked builds so tests can
    /// assert that synchronous chains do not pay a hop per round. Zero otherwise.
    threadlocal var submission_count: if (check_submissions) usize else void =
        if (check_submissions) 0 else {};

    pub fn submissions() usize {
        return if (check_submissions) submission_count else 0;
    }

    /// Detach any enclosing trampoline while entering a blocking wait (such as
    /// a nested syncWait) so inner work cannot queue behind the suspended frame.
    pub fn suspendActive() Suspended {
        const previous = current;
        current = null;
        return previous;
    }

    pub fn restoreActive(previous: Suspended) void {
        current = previous;
    }

    pub const Schedule = scheduled.Schedule(TrampolineScheduler);
    pub fn schedule(self: TrampolineScheduler) Schedule {
        return scheduled.schedule(self);
    }
    pub fn submit(self: TrampolineScheduler, task: *Task) void {
        if (check_submissions) submission_count += 1;
        if (current) |state| {
            const address = @intFromPtr(&task);
            const distance = @max(address, state.origin) - @min(address, state.origin);
            if (state.depth < state.scheduler.max_depth and distance < state.scheduler.max_stack_bytes) {
                state.depth += 1;
                defer state.depth -= 1;
                task.run(task);
            } else state.tasks.append(task);
        } else {
            var state: State = .{ .scheduler = self, .origin = @intFromPtr(&task) };
            current = &state;
            defer current = null;
            task.run(task);
            state.drain();
        }
    }
};
