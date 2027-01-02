//! Test events for coordinating worker threads.
const std = @import("std");
const ex = @import("zigexec");
pub const Empty = @Tuple(&.{});
pub const Ints = @Tuple(&.{i64});
pub fn double(value: i64) i64 {
    return value * 2;
}

pub const Event = struct {
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    signaled: bool = false,
    pub fn set(self: *@This()) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.signaled = true;
        self.condition.broadcast(std.testing.io);
    }
    pub fn wait(self: *@This()) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        while (!self.signaled) self.condition.waitUncancelable(std.testing.io, &self.mutex);
    }
};
pub const IntCapture = struct {
    values: ?Ints = null,
    err: ?anyerror = null,
    stopped: bool = false,
    completions: usize = 0,
    pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
        return .{ .allocator = std.testing.allocator };
    }
    pub fn setValue(self: *@This(), result: anyerror!Ints) void {
        const values = result catch |err| {
            self.err = err;
            self.completions += 1;
            return;
        };
        self.values = values;
        self.completions += 1;
    }
    pub fn setStopped(self: *@This()) void {
        self.stopped = true;
        self.completions += 1;
    }
};

/// Completes only via a stop callback, with no polling or scheduler.
pub const AwaitStop = struct {
    entered: ?*Event = null,
    pub const Values = Empty;
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            entered: ?*Event,
            callback: ex.protocol.stop_token.StopCallback = .{},
            pub fn start(self: *@This()) void {
                const entered = self.entered;
                if (entered) |event| event.set();
                self.callback.init(self.receiver.getEnv().stop_token, self, canceled);
            }
            fn canceled(ctx: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const receiver = self.receiver;
                self.callback.deinit();
                receiver.setStopped();
            }
        };
    }
    pub fn connectInto(self: AwaitStop, out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver), .entered = self.entered };
    }
};

/// The test scheduler may run the job inline, post it or hold it at a gate.
pub fn HookSender(comptime Owner: type) type {
    return struct {
        owner: *Owner,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                owner: *Owner,
                receiver: R,
                task: ex.ScheduleTask = .{ .run = finish },
                pub fn start(self: *@This()) void {
                    self.owner.submitHook(&self.task);
                }
                fn finish(task: *ex.ScheduleTask) void {
                    const self: *@This() = @fieldParentPtr("task", task);
                    if (@hasDecl(Owner, "hookFinished")) self.owner.hookFinished();
                    self.receiver.setValue(Empty{});
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .owner = self.owner, .receiver = receiver };
        }
    };
}
