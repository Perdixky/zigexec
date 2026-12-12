//! Admission-bounded executor for blocking system calls. A queued job checks
//! stop before it starts. An executing job retains its inputs until it returns.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const ScheduleTask = @import("../detail/task.zig").Task;
const ThreadPool = @import("../schedulers/thread_pool.zig").ThreadPool;

const Worker = @This();
pool: *ThreadPool,
allocator: std.mem.Allocator,
capacity: usize,
active: std.atomic.Value(usize) = .init(0),

/// The allocator must support calls from the submitting and worker threads.
pub fn init(allocator: std.mem.Allocator, threads: usize, capacity: usize) !Worker {
    if (capacity == 0) return error.InvalidWorkerCapacity;
    return .{ .pool = try ThreadPool.init(allocator, threads), .allocator = allocator, .capacity = capacity };
}

/// Call after retiring all operations that use this worker.
pub fn deinit(self: *Worker) void {
    self.pool.deinit();
}

fn submit(self: *Worker, task: *ScheduleTask) !void {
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
                receiver: core.TypedReceiver(Values, R),
                task: ScheduleTask = .{ .run = execute },
                output: Values = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (self.sender.worker) |worker| {
                        worker.submit(&self.task) catch |err| return self.receiver.setError(err);
                    } else self.run();
                }
                fn execute(task: *ScheduleTask) void {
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
    return fluent.Sender(JobImpl(Spec));
}

pub fn job(worker: ?*Worker, spec: anytype) Job(@TypeOf(spec)) {
    return fluent.asSender(JobImpl(@TypeOf(spec)){ .worker = worker, .spec = spec });
}

/// Separates a blocking job's lifetime from the receiver. Spec and the allocator
/// it uses must remain valid until Worker.deinit. The result is discarded when
/// cancellation has already claimed the receiver.
pub fn DetachedJob(comptime Spec: type) type {
    return fluent.Sender(Detached(Spec));
}

pub fn detachedJob(worker: *Worker, spec: anytype) DetachedJob(@TypeOf(spec)) {
    return fluent.asSender(Detached(@TypeOf(spec)){ .worker = worker, .spec = spec });
}

fn Detached(comptime Spec: type) type {
    return struct {
        worker: *Worker,
        spec: Spec,
        pub const Values = Spec.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: core.TypedReceiver(Values, R),
                const Op = @This();
                const Completion = core.Completion(Values);

                pub fn start(self: *Op) void {
                    const token = self.receiver.getEnv().toDynamic().stop_token;
                    if (token.stopRequested()) return self.receiver.setStopped();
                    const state = self.sender.worker.allocator.create(State) catch |err| return self.receiver.setError(err);
                    state.* = .{ .sender = self.sender, .receiver = self.receiver };
                    state.stop.init(token, state, State.cancel);
                    self.sender.worker.submit(&state.task) catch |err| {
                        state.publish(.{ .err = err }, false);
                        state.drop(); // No task was queued.
                    };
                    state.publish(null, true);
                }

                const State = struct {
                    sender: Self,
                    receiver: core.TypedReceiver(Values, R),
                    refs: std.atomic.Value(u8) = .init(2),
                    mutex: blocking.Mutex = .{},
                    stop: core.StopCallback = .{},
                    task: ScheduleTask = .{ .run = execute },
                    ready: bool = false,
                    claimed: bool = false,
                    pending: ?Completion = null,

                    fn cancel(ctx: *anyopaque) void {
                        const state: *State = @ptrCast(@alignCast(ctx));
                        state.publish(.stopped, false);
                    }
                    fn execute(task: *ScheduleTask) void {
                        const state: *State = @fieldParentPtr("task", task);
                        state.mutex.lock();
                        const stopped = state.claimed or (state.pending != null and state.pending.? == .stopped);
                        state.mutex.unlock();
                        const result: Completion = if (stopped) .stopped else if (state.sender.spec.run()) |values| .{ .value = values } else |err| .{ .err = err };
                        state.sender.worker.retire();
                        state.publish(result, false);
                        state.drop();
                    }
                    fn publish(state: *State, incoming: ?Completion, arm: bool) void {
                        var discarded: ?Completion = null;
                        state.mutex.lock();
                        if (arm) state.ready = true;
                        if (incoming) |result| {
                            if (state.claimed or state.pending != null) {
                                discarded = result;
                            } else state.pending = result;
                        }
                        const deliver = if (state.ready and !state.claimed) state.pending else null;
                        if (deliver != null) {
                            state.claimed = true;
                            state.pending = null;
                        }
                        state.mutex.unlock();
                        if (discarded) |result| if (result == .value) state.sender.spec.discard(result.value);
                        if (deliver) |result| {
                            state.stop.deinit();
                            const receiver = state.receiver;
                            state.drop();
                            receiver.complete(&result);
                        }
                    }
                    fn drop(state: *State) void {
                        if (state.refs.fetchSub(1, .acq_rel) == 1) state.sender.worker.allocator.destroy(state);
                    }
                };
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

test "detached blocking job publishes cancellation before retiring its result" {
    const RunLoop = @import("../schedulers/run_loop.zig").RunLoop;
    const Semaphore = @import("../sync/root.zig").Semaphore;
    const Connection = @import("../execution/connect.zig").Connection;
    const Spec = struct {
        entered: *RunLoop,
        gate: *Semaphore,
        discarded: *RunLoop,
        pub const Values = @Tuple(&.{u8});
        pub fn run(self: @This()) !Values {
            self.entered.finish();
            _ = try self.gate.acquire().syncWait(.{});
            return .{42};
        }
        pub fn discard(self: @This(), result: Values) void {
            std.debug.assert(result[0] == 42);
            self.discarded.finish();
        }
    };
    const Receiver = struct {
        token: core.StopToken,
        stopped: *bool,
        pub fn getEnv(self: @This()) core.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(_: @This(), _: *const Spec.Values) void {
            unreachable;
        }
        pub fn setError(_: @This(), _: anyerror) void {
            unreachable;
        }
        pub fn setStopped(self: @This()) void {
            self.stopped.* = true;
        }
    };
    var worker = try Worker.init(std.testing.allocator, 1, 1);
    defer worker.deinit();
    var stop: core.StopSource = .{};
    defer stop.deinit();
    var entered: RunLoop = .{};
    var discarded: RunLoop = .{};
    var gate = try Semaphore.init(0, 1);
    var stopped = false;
    {
        const pending_job = detachedJob(&worker, Spec{ .entered = &entered, .gate = &gate, .discarded = &discarded });
        var operation: Connection(@TypeOf(pending_job), Receiver) = undefined;
        core.connectInto(&operation, pending_job, Receiver{ .token = stop.token(), .stopped = &stopped });
        operation.start();
        entered.run();
        _ = stop.requestStop();
    }
    try gate.release();
    discarded.run();
    try std.testing.expect(stopped);
}

test "detached jobs allocate state through the worker allocator" {
    const Spec = struct {
        pub const Values = @Tuple(&.{});
        pub fn run(_: @This()) !Values {
            unreachable;
        }
        pub fn discard(_: @This(), _: Values) void {
            unreachable;
        }
    };

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var worker = try Worker.init(failing.allocator(), 1, 1);
    defer worker.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, detachedJob(&worker, Spec{}).syncWait(.{}));
    try std.testing.expect(failing.has_induced_failure);
}
