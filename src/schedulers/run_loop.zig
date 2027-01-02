//! Single-consumer FIFO run loop and its borrowed scheduler handle.
//! Keep the loop at a stable address while schedulers exist. Run it on a
//! dedicated thread, or use connect/start and drive run() on the current thread.
const blocking = @import("../detail/blocking.zig");
const Fifo = @import("../detail/fifo.zig").Fifo;
const Task = @import("../detail/task.zig").Task;
const scheduled = @import("../detail/scheduled.zig");

/// An event source owned by this thread can make progress while a caller
/// waits. Return false once all sources are closed so the loop can fall
/// back to waiting on its condition variable.
pub threadlocal var drive: ?*const fn (*RunLoop) bool = null;

const Waker = struct {
    context: *anyopaque,
    wake: *const fn (*anyopaque) void,
};

pub const RunLoop = struct {
    mutex: blocking.Mutex = .{},
    ready: blocking.Condition = .{},
    tasks: Fifo(Task, "link") = .{},
    closed: bool = false,
    waker: ?Waker = null,

    pub const Scheduler = struct {
        loop: *RunLoop,
        pub const submit_timing = .asynchronous;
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
        if (self.waker) |w| w.wake(w.context) else self.ready.signal();
    }

    pub fn run(self: *RunLoop) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (!self.tasks.isEmpty()) {
                // Bound each turn so self-rescheduling tasks cannot starve I/O.
                var batch = self.tasks;
                self.tasks = .{};
                self.mutex.unlock();
                while (batch.pop()) |task| task.run(task);
                self.mutex.lock();
            }
            if (self.closed) {
                if (self.tasks.isEmpty()) return;
                continue;
            }
            if (drive) |pump| {
                self.mutex.unlock();
                const active = pump(self);
                self.mutex.lock();
                if (active) continue;
            }
            if (self.tasks.isEmpty() and !self.closed) self.ready.wait(&self.mutex);
        }
    }

    /// Close submissions, drain queued work, and let run() return.
    pub fn finish(self: *RunLoop) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closed = true;
        if (self.waker) |w| w.wake(w.context) else self.ready.broadcast();
    }
};

/// Publish the wake target under the same lock as submit/finish. A
/// completion arriving before publication prevents the driver sleeping.
pub fn beginWait(self: *RunLoop, waker: Waker) bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.closed or !self.tasks.isEmpty()) return false;
    self.waker = waker;
    return true;
}

pub fn endWait(self: *RunLoop) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.waker = null;
}
