//! Single-consumer FIFO run loop and its borrowed scheduler handle.
//! Keep the loop at a stable address while schedulers exist. Run it on a
//! dedicated thread, or use connect/start and drive run() on the current thread.
const blocking = @import("../detail/blocking.zig");
const Fifo = @import("../detail/fifo.zig").Fifo;
const Task = @import("../detail/task.zig").Task;
const scheduled = @import("../detail/scheduled.zig");

pub const RunLoop = struct {
    mutex: blocking.Mutex = .{},
    ready: blocking.Condition = .{},
    tasks: Fifo(Task, "link") = .{},
    closed: bool = false,

    pub const Scheduler = struct {
        loop: *RunLoop,
        pub const Schedule = scheduled.Schedule(Scheduler);
        pub fn schedule(self: Scheduler) Schedule {
            return scheduled.schedule(self);
        }
        pub fn submit(self: Scheduler, task: *Task) error{SchedulerStopped}!void {
            return self.loop.submit(task);
        }
    };

    pub fn getScheduler(self: *RunLoop) Scheduler {
        return .{ .loop = self };
    }

    fn submit(self: *RunLoop, task: *Task) error{SchedulerStopped}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed) return error.SchedulerStopped;
        self.tasks.append(task);
        self.ready.signal();
    }

    fn take(self: *RunLoop) ?*Task {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.tasks.isEmpty() and !self.closed) self.ready.wait(&self.mutex);
        return self.tasks.pop();
    }

    pub fn run(self: *RunLoop) void {
        while (self.take()) |task| task.run(task);
    }

    /// Close submissions, drain queued work, and let run() return.
    pub fn finish(self: *RunLoop) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closed = true;
        self.ready.broadcast();
    }
};
