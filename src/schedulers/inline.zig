const Task = @import("../detail/task.zig").Task;
const scheduled = @import("../detail/scheduled.zig");

pub const InlineScheduler = struct {
    pub const Schedule = scheduled.Schedule(InlineScheduler);
    pub fn schedule(self: InlineScheduler) Schedule {
        return scheduled.schedule(self);
    }
    pub fn submit(_: InlineScheduler, task: *Task) void {
        task.run(task);
    }
};
