//! Admission-bounded executor for blocking system calls. A queued job checks
//! stop before it starts. An executing job retains its inputs until it returns.
const std = @import("std");
const ex = @import("../root.zig");

const Worker = @This();
pool: *ex.ThreadPool,
capacity: usize,
active: std.atomic.Value(usize) = .init(0),

pub fn init(allocator: std.mem.Allocator, threads: usize, capacity: usize) !Worker {
    if (capacity == 0) return error.InvalidWorkerCapacity;
    return .{ .pool = try ex.ThreadPool.init(allocator, threads), .capacity = capacity };
}

/// Call after retiring all operations that use this worker.
pub fn deinit(self: *Worker) void {
    self.pool.deinit();
}

fn submit(self: *Worker, task: *ex.ScheduleTask) !void {
    var active = self.active.load(.monotonic);
    while (active < self.capacity) {
        active = self.active.cmpxchgWeak(active, active + 1, .acq_rel, .monotonic) orelse {
            self.pool.getScheduler().submit(task) catch |err| {
                self.retire();
                return err;
            };
            return;
        };
    }
    return error.WorkerQueueFull;
}

fn retire(self: *Worker) void {
    _ = self.active.fetchSub(1, .release);
}

fn JobImpl(comptime Spec: type) type {
    return struct {
        worker: ?*Worker,
        spec: Spec,
        pub const Values = Spec.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: ex.TypedReceiver(Values, R),
                task: ex.ScheduleTask = .{ .run = execute },
                output: Values = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (self.sender.worker) |worker| {
                        worker.submit(&self.task) catch |err| return self.receiver.setError(err);
                    } else self.run();
                }
                fn execute(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    self.run();
                }
                fn run(self: *Op) void {
                    const token = self.receiver.getEnv().stop_token;
                    const result = if (token.stopRequested()) error.Canceled else self.sender.spec.run();
                    if (self.sender.worker) |worker| worker.retire();
                    self.output = result catch |err| {
                        if (token.stopRequested() or err == error.Canceled) return self.receiver.setStopped();
                        return self.receiver.setError(err);
                    };
                    if (token.stopRequested()) {
                        if (@hasDecl(Spec, "discard")) self.sender.spec.discard(self.output);
                        return self.receiver.setStopped();
                    }
                    self.receiver.setValue(&self.output);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn Job(comptime Spec: type) type {
    return ex.Sender(JobImpl(Spec));
}

pub fn job(worker: ?*Worker, spec: anytype) Job(@TypeOf(spec)) {
    return ex.asSender(JobImpl(@TypeOf(spec)){ .worker = worker, .spec = spec });
}
