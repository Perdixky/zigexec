//! CPU-bound microbenchmarks for the execution machinery itself. Unlike the TCP
//! echo comparison, these keep the kernel network stack out of the measurement
//! so per-operation framework costs are visible.
//!
//!   zig build bench -Doptimize=ReleaseFast [-- filter]
//!
//! Each line reports the median of several runs in ns per operation.
const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const connections = ex.execution.connect;
const linux = std.os.linux;
const Io = ex.io.For(*ex.IoUring);

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

var sink: u64 = 0;

const Inc = struct {
    pub fn call(_: @This(), value: i64) i64 {
        return value + 1;
    }
};
const Countdown = struct {
    remaining: *usize,
    pub fn call(self: @This()) bool {
        self.remaining.* -= 1;
        return self.remaining.* == 0;
    }
};

fn syncWaitJust(n: usize) !void {
    for (0..n) |i| {
        const result = (try ex.just(.{@as(i64, @intCast(i))}).then(Inc, .{}).syncWait(.{})).?;
        std.mem.doNotOptimizeAway(result[0]);
        sink +%= @intCast(result[0]);
    }
}

// A single allocator and identical work keep the two spawn paths comparable.
// The join is amortized over the batch. Future observation includes syncWait.
var allocations = std.testing.FailingAllocator.init(std.heap.c_allocator, .{});
fn allocEnv() struct { allocator: std.mem.Allocator } {
    return .{ .allocator = allocations.allocator() };
}
fn record(i: usize) void {
    sink +%= i;
}
fn spawnBatch(n: usize) !void {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    for (0..n) |i| try ex.spawn(ex.just(i).then(record, .{}), scope.getToken(), allocEnv());
    _ = try scope.join().syncWait(.{});
}
fn observeBatch(n: usize) !void {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    for (0..n) |i| {
        const task = try ex.spawnFuture(ex.just(i), scope.getToken(), allocEnv());
        record((try task.syncWait(.{})).?[0]);
    }
    _ = try scope.join().syncWait(.{});
}
fn scopedBatch(n: usize) !void {
    const Work = struct {
        fn run(token: ex.AsyncScopeToken, count: usize) !void {
            for (0..count) |i| try token.spawn(ex.just(i).then(record, .{}));
        }
    };
    _ = try ex.just(n).letAsyncScope(Work.run, .{}).syncWait(allocEnv());
}
fn emptyScope(n: usize) !void {
    const Work = struct {
        fn run(_: ex.AsyncScopeToken, i: usize) void {
            record(i);
        }
    };
    for (0..n) |i| _ = try ex.just(i).letAsyncScope(Work.run, .{}).syncWait(.{});
}

// A round trip transfers one item. Both operations and the receiver are
// caller-owned. No syncWait or thread creation in the timed inner loop.
const QueueBench = struct {
    const Mode = enum { attempt, buffered, handoff, affine };
    const Consumer = struct {
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{ .start_scheduler = .init(ex.InlineScheduler{}) };
        }
        pub fn setValue(_: *@This(), result: anytype) void {
            const values = result catch unreachable;
            if (values.len == 1) {
                const value = values[0];
                record(if (@TypeOf(value) == ?usize) value.? else value);
            }
        }
        pub fn setStopped(_: *@This()) void {
            unreachable;
        }
    };
    fn run(comptime mode: Mode, n: usize) !void {
        var allocator = std.testing.FailingAllocator.init(std.heap.c_allocator, .{ .fail_index = 1 });
        var q = try ex.sync.Channel(usize).init(allocator.allocator(), 32);
        defer q.deinit();
        var receiver: Consumer = .{};
        for (0..n) |i| {
            if (mode == .attempt) {
                try q.tryPush(i);
                record(try q.tryPop());
            } else {
                var push = if (mode == .affine) q.asyncPush(i) else q.send(i);
                var pop = if (mode == .affine) q.asyncPop() else q.receive();
                var first: connections.Connection(@TypeOf(push), *Consumer) = undefined;
                var second: connections.Connection(@TypeOf(pop), *Consumer) = undefined;
                connections.connectInto(&first, &push, &receiver);
                connections.connectInto(&second, &pop, &receiver);
                if (mode == .handoff) second.start();
                first.start();
                if (mode != .handoff) second.start();
            }
        }
        if (allocator.allocations != 1 or allocator.has_induced_failure) return error.UnexpectedAllocation;
    }
};

fn repeatInline(n: usize) !void {
    var remaining = n;
    _ = try ex.just(.{}).then(Countdown, .{&remaining}).repeatUntil().syncWait(.{});
}

fn whenAll3(n: usize) !void {
    for (0..n) |i| {
        const v: i64 = @intCast(i);
        const result = (try ex.whenAll(.{ ex.just(.{v}), ex.just(.{v}), ex.just(.{v}) }).syncWait(.{})).?;
        std.mem.doNotOptimizeAway(result[0]);
        sink +%= @intCast(result[0] + result[1] + result[2]);
    }
}

fn letValueChain(n: usize) !void {
    const Next = struct {
        pub fn call(_: @This(), value: i64) ex.Just(.{i64}) {
            return ex.just(.{value + 1});
        }
    };
    var remaining = n;
    const Step = struct {
        remaining: *usize,
        pub fn call(self: @This(), _: i64) bool {
            self.remaining.* -= 1;
            return self.remaining.* == 0;
        }
    };
    _ = try ex.just(.{@as(i64, 1)}).letValue(Next, .{}).then(Step, .{&remaining}).repeatUntil().syncWait(.{});
}

/// Every iteration is a real enqueue/dequeue on a RunLoop driven by this thread.
fn runLoopSchedule(n: usize) !void {
    var loop: ex.RunLoop = .{};
    var remaining = n;
    const Done = struct {
        loop: *ex.RunLoop,
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch @panic("run loop failed");
            self.loop.finish();
        }
        pub fn setStopped(_: *@This()) void {
            @panic("run loop stopped");
        }
    };
    var done: Done = .{ .loop = &loop };
    var sender = ex.schedule(loop.getScheduler()).then(Countdown, .{&remaining}).repeatUntil();
    var operation: connections.Connection(@TypeOf(sender), *Done) = undefined;
    connections.connectInto(&operation, &sender, &done);
    operation.start();
    loop.run();
}

/// Round trip: hop onto a worker and back to the waiting thread.
fn poolRoundTrip(pool: *ex.ThreadPool, n: usize) !void {
    for (0..n) |i| {
        const result = (try ex.just(.{@as(i64, @intCast(i))}).startsOn(pool.getScheduler()).then(Inc, .{}).syncWait(.{})).?;
        sink +%= @intCast(result[0]);
    }
}

/// Eight independent loops of pool hops joined once, contending on the queue.
fn poolFanOut(pool: *ex.ThreadPool, n: usize) !void {
    const per = n / 8;
    var counters: [8]usize = @splat(per);
    const s = pool.getScheduler();
    const Loop = struct {
        fn make(scheduler: ex.ThreadPool.Scheduler, counter: *usize) ex.RepeatUntil(ex.Then(ex.Schedule(ex.ThreadPool.Scheduler), Countdown, .{})) {
            return ex.schedule(scheduler).then(Countdown, .{counter}).repeatUntil();
        }
    };
    _ = try ex.whenAll(.{
        Loop.make(s, &counters[0]), Loop.make(s, &counters[1]), Loop.make(s, &counters[2]), Loop.make(s, &counters[3]),
        Loop.make(s, &counters[4]), Loop.make(s, &counters[5]), Loop.make(s, &counters[6]), Loop.make(s, &counters[7]),
    }).syncWait(.{});
}

/// Start and wait from the caller every time, reusing the same ring.
fn uringNopSyncWait(context: *ex.IoUring, n: usize) !void {
    for (0..n) |_| {
        _ = (try context.getScheduler().scheduleNop().syncWait(.{})) orelse return error.UnexpectedStop;
    }
}

/// One nop at a time, with one syncWait for the entire chain.
fn uringNopSerial(context: *ex.IoUring, n: usize) !void {
    var remaining = n;
    _ = try context.getScheduler().scheduleNop().then(Countdown, .{&remaining}).repeatUntil().syncWait(.{});
}

fn uringScheduleSerial(context: *ex.IoUring, n: usize) !void {
    var remaining = n;
    _ = try context.getScheduler().schedule().then(Countdown, .{&remaining}).repeatUntil().syncWait(.{});
}

/// Many independent nop loops on the reactor, similar in shape to the echo
/// server's per-connection repeat loops but without socket work.
fn Lanes(comptime stoppable: bool) type {
    return struct {
        const lane_count = 256;
        const Base = ex.RepeatUntil(ex.Then(Io.ScheduleNop, Countdown, .{}));
        const Loop = if (stoppable) ex.WithStopToken(Base) else Base;
        const Lane = struct {
            group: *Group,
            remaining: usize,
            operation: connections.Connection(Loop, *Lane) = undefined,
            pub fn getEnv(_: *Lane) environment.UnstoppableEnv {
                return .{};
            }
            pub fn setValue(self: *Lane, result: anyerror!ex.Values(.{})) void {
                _ = result catch @panic("lane failed");
                self.group.finished += 1;
                if (self.group.finished == lane_count) self.group.done.finish();
            }
            pub fn setStopped(_: *Lane) void {
                @panic("lane stopped");
            }
        };
        const Group = struct {
            context: *ex.IoUring,
            lanes: [lane_count]Lane = undefined,
            finished: usize = 0,
            done: ex.RunLoop = .{},
            stop: ex.protocol.stop_token.StopSource = .{},
            launch_task: ex.ScheduleTask = .{ .run = launch },
            fn launch(task: *ex.ScheduleTask) void {
                const self: *Group = @fieldParentPtr("launch_task", task);
                for (&self.lanes) |*lane| {
                    const base = self.context.getScheduler().scheduleNop();
                    const loop = base.then(Countdown, .{&lane.remaining}).repeatUntil();
                    var work = if (stoppable) loop.withStopToken(self.stop.token()) else loop;
                    connections.connectInto(&lane.operation, &work, lane);
                    lane.operation.start();
                }
            }
        };
        fn run(context: *ex.IoUring, n: usize) !void {
            const group = try std.heap.page_allocator.create(Group);
            defer std.heap.page_allocator.destroy(group);
            group.* = .{ .context = context };
            for (&group.lanes) |*lane| lane.* = .{ .group = group, .remaining = n / lane_count };
            try context.getScheduler().submit(&group.launch_task);
            group.done.run();
        }
    };
}

/// Hand-written io_uring loop with the same concurrency, for a lower bound.
fn rawUringLanes(n: usize) !void {
    var ring = try linux.IoUring.init(64, 0);
    defer ring.deinit();
    const lanes = 256;
    var remaining: [lanes]usize = @splat(n / lanes);
    var queued: [lanes]u32 = undefined;
    var queued_len: usize = lanes;
    for (&queued, 0..) |*q, i| q.* = @intCast(i);
    var live: usize = lanes;
    var cqes: [64]linux.io_uring_cqe = undefined;
    while (live > 0) {
        while (queued_len > 0) {
            const sqe = ring.get_sqe() catch break;
            queued_len -= 1;
            sqe.prep_nop();
            sqe.user_data = queued[queued_len];
        }
        _ = try ring.submit_and_wait(if (queued_len > 0) 0 else 1);
        const count = try ring.copy_cqes(&cqes, 0);
        for (cqes[0..count]) |cqe| {
            const lane: u32 = @intCast(cqe.user_data);
            remaining[lane] -= 1;
            if (remaining[lane] == 0) live -= 1 else {
                queued[queued_len] = lane;
                queued_len += 1;
            }
        }
    }
}

fn matches(name: []const u8, filter: ?[]const u8) bool {
    return if (filter) |f| std.mem.indexOf(u8, name, f) != null else true;
}

fn measure(name: []const u8, filter: ?[]const u8, ops: usize, runs: usize, function: anytype, args: anytype) !void {
    if (!matches(name, filter)) return;
    // Warm up allocator paths, page faults, and worker threads.
    try @call(.auto, function, args ++ .{@max(ops / 10, 1)});
    var samples: [16]f64 = undefined;
    for (samples[0..runs]) |*sample| {
        const begin = now();
        try @call(.auto, function, args ++ .{ops});
        sample.* = @as(f64, @floatFromInt(now() - begin)) / @as(f64, @floatFromInt(ops));
    }
    std.mem.sort(f64, samples[0..runs], {}, std.sort.asc(f64));
    if (std.mem.startsWith(u8, name, "scope/")) {
        const before = allocations;
        try @call(.auto, function, args ++ .{ops});
        const count = allocations.allocations - before.allocations;
        if (count != allocations.deallocations - before.deallocations or allocations.allocated_bytes != allocations.freed_bytes)
            return error.UnreleasedScopeStorage;
        std.debug.print("{s}  {d} allocations, {d} B/op\n", .{ name, count / ops, (allocations.allocated_bytes - before.allocated_bytes) / ops });
    }
    std.debug.print("{s:<28} {d:>10.1} ns/op   (min {d:.1}, max {d:.1})\n", .{ name, samples[runs / 2], samples[0], samples[runs - 1] });
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const filter = args.next();
    const runs = 7;

    try measure("sync_wait/just.then", filter, 1_000_000, runs, syncWaitJust, .{});
    if (matches("scope/spawn", filter)) {
        const Probe = struct {
            pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{})) void {}
            pub fn setStopped(_: *@This()) void {}
            pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
                return .{};
            }
        };
        const Task = @TypeOf(ex.just(@as(usize, 0)).then(record, .{}));
        const Scoped = struct {
            fn call(_: ex.AsyncScopeToken) void {}
        };
        const Bound = @TypeOf(ex.just(.{}).letAsyncScope(Scoped.call, .{}));
        std.debug.print("scope/empty operation {d} bytes\n", .{@sizeOf(connections.Connection(Bound, *Probe))});
        std.debug.print("scope/inline task operation {d} bytes\n", .{@sizeOf(connections.Connection(Task, *Probe))});
    }
    try measure("scope/spawn", filter, 200_000, runs, spawnBatch, .{});
    try measure("scope/future_wait", filter, 100_000, runs, observeBatch, .{});
    try measure("scope/let_spawn", filter, 200_000, runs, scopedBatch, .{});
    try measure("scope/let_empty_wait", filter, 100_000, runs, emptyScope, .{});
    inline for (comptime std.meta.tags(QueueBench.Mode)) |mode| {
        try measure("queue/" ++ @tagName(mode), filter, 500_000, runs, QueueBench.run, .{mode});
    }
    try measure("repeat_until/inline", filter, 10_000_000, runs, repeatInline, .{});
    try measure("let_value/repeat", filter, 10_000_000, runs, letValueChain, .{});
    try measure("when_all/3xjust", filter, 1_000_000, runs, whenAll3, .{});
    try measure("run_loop/schedule", filter, 5_000_000, runs, runLoopSchedule, .{});

    const round_trip = "thread_pool/round_trip";
    const fan_out = "thread_pool/fan_out_8";
    const fan_out_single = "thread_pool/fan_out_8_1worker";
    if (matches(round_trip, filter) or matches(fan_out, filter)) {
        const pool = try ex.ThreadPool.init(std.heap.page_allocator, 4);
        defer pool.deinit();
        try measure(round_trip, filter, 100_000, runs, poolRoundTrip, .{pool});
        try measure(fan_out, filter, 800_000, runs, poolFanOut, .{pool});
    }
    if (matches(fan_out_single, filter)) {
        const single = try ex.ThreadPool.init(std.heap.page_allocator, 1);
        defer single.deinit();
        try measure(fan_out_single, filter, 800_000, runs, poolFanOut, .{single});
    }

    const schedule_serial = "io_uring/schedule_serial";
    const nop_sync_wait = "io_uring/nop_sync_wait";
    const nop_serial = "io_uring/nop_serial";
    const nop_lanes = "io_uring/nop_256_lanes";
    const nop_stoppable = "io_uring/nop_256_stoppable";
    if (matches(schedule_serial, filter) or matches(nop_sync_wait, filter) or matches(nop_serial, filter) or
        matches(nop_lanes, filter) or matches(nop_stoppable, filter))
    {
        const context = try ex.IoUring.init(std.heap.page_allocator, .{});
        defer context.deinit();
        try measure(schedule_serial, filter, 1_000_000, runs, uringScheduleSerial, .{context});
        try measure(nop_sync_wait, filter, 50_000, runs, uringNopSyncWait, .{context});
        try measure(nop_serial, filter, 1_000_000, runs, uringNopSerial, .{context});
        try measure(nop_lanes, filter, 5_120_000, runs, Lanes(false).run, .{context});
        try measure(nop_stoppable, filter, 5_120_000, runs, Lanes(true).run, .{context});
    }
    try measure("raw_uring/nop_256_lanes", filter, 5_120_000, runs, rawUringLanes, .{});
    std.mem.doNotOptimizeAway(sink);
}
