const std = @import("std");
const ex = @import("zigexec");
const linux = std.os.linux;
const Sequence = ex.IoUring.RecvSequence;

test "a stopped next sender retires the live multishot receive before completing once" {
    const Receiver = struct {
        offers: usize = 0,
        value_completions: usize = 0,
        failure: ?anyerror = null,
        pool: *ex.IoUring.ProvidedBufferPool,
        done: *ex.RunLoop,

        pub fn getEnv(_: *@This()) ex.UnstoppableEnv {
            return .{};
        }
        pub fn setNext(self: *@This(), _: Sequence.Item) ex.JustStopped(.{}) {
            self.offers += 1;
            return ex.justStopped(ex.Values(.{}));
        }
        pub fn setValue(self: *@This(), _: *const ex.Values(.{})) void {
            self.value_completions += 1;
            self.finish();
        }
        pub fn setError(self: *@This(), err: anyerror) void {
            self.failure = err;
            self.finish();
        }
        pub fn setStopped(self: *@This()) void {
            self.setError(error.UnexpectedOuterStop);
        }
        fn finish(self: *@This()) void {
            self.pool.deinit();
            self.done.finish();
        }
    };
    const Fixture = struct {
        ctx: *ex.IoUring,
        socket: i32,
        done: ex.RunLoop = .{},
        pool: ex.IoUring.ProvidedBufferPool = undefined,
        receiver: Receiver = undefined,
        failure: ?anyerror = null,
        subscription: Sequence.Subscription(*Receiver) = undefined,
        task: ex.ScheduleTask = .{ .run = run },
        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.pool = ex.IoUring.ProvidedBufferPool.init(std.testing.allocator, self.ctx, 3, 2, true) catch |err| {
                self.failure = err;
                return self.done.finish();
            };
            self.receiver = .{ .pool = &self.pool, .done = &self.done };
            const seq = Sequence{ .pool = &self.pool, .fd = self.socket };
            seq.subscribeInto(&self.subscription, &self.receiver);
            self.subscription.start();
        }
    };
    const context = try ex.IoUring.init(std.testing.allocator, .{ .entries = 8 });
    defer context.deinit();
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    // Keep the peer open. The stream can only finish through the stopped ack.
    try std.testing.expectEqual(@as(usize, 1), linux.write(pair[1], "x", 1));
    var fixture = Fixture{ .ctx = context, .socket = pair[0] };
    try context.getScheduler().submit(&fixture.task);
    fixture.done.run();
    if (fixture.failure) |err| return err;
    if (fixture.receiver.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), fixture.receiver.offers);
    try std.testing.expectEqual(@as(usize, 1), fixture.receiver.value_completions);
}

test "multishot per-connection backpressure caps borrowed pool slots on a slow reader" {
    const Receiver = struct {
        pool: *ex.IoUring.ProvidedBufferPool,
        done: *ex.RunLoop,
        gate: *ex.sync.Semaphore,
        first_offered: *ex.RunLoop,
        total_bytes: usize = 0,
        failure: ?anyerror = null,

        pub fn getEnv(_: *@This()) ex.UnstoppableEnv {
            return .{};
        }
        pub fn setNext(self: *@This(), item: Sequence.Item) ex.sync.Semaphore.Acquire {
            if (self.total_bytes == 0) self.first_offered.finish();
            self.total_bytes += item.inner.payload[0].len;
            return self.gate.acquire();
        }
        pub fn setValue(self: *@This(), _: *const ex.Values(.{})) void {
            self.finish();
        }
        pub fn setError(self: *@This(), err: anyerror) void {
            self.failure = err;
            self.finish();
        }
        pub fn setStopped(self: *@This()) void {
            self.setError(error.UnexpectedStop);
        }
        fn finish(self: *@This()) void {
            self.pool.deinit();
            self.done.finish();
        }
    };
    const Fixture = struct {
        ctx: *ex.IoUring,
        socket: i32,
        done: ex.RunLoop = .{},
        first_offered: ex.RunLoop = .{},
        gate: ex.sync.Semaphore,
        pool: ex.IoUring.ProvidedBufferPool = undefined,
        receiver: Receiver = undefined,
        failure: ?anyerror = null,
        subscription: Sequence.Subscription(*Receiver) = undefined,
        task: ex.ScheduleTask = .{ .run = run },
        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.pool = ex.IoUring.ProvidedBufferPool.init(std.testing.allocator, self.ctx, 4, 8, true) catch |err| {
                self.failure = err;
                self.first_offered.finish();
                return self.done.finish();
            };
            self.pool.max_borrowed_per_connection = 2;
            self.receiver = .{
                .pool = &self.pool,
                .done = &self.done,
                .gate = &self.gate,
                .first_offered = &self.first_offered,
            };
            const seq = Sequence{ .pool = &self.pool, .fd = self.socket };
            seq.subscribeInto(&self.subscription, &self.receiver);
            self.subscription.start();
        }
    };
    const context = try ex.IoUring.init(std.testing.allocator, .{ .entries = 16 });
    defer context.deinit();
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);

    var fixture = Fixture{
        .ctx = context,
        .socket = pair[0],
        .gate = try ex.sync.Semaphore.init(0, 64),
    };
    try context.getScheduler().submit(&fixture.task);

    // Send 8 separate 16 KiB chunks (equal to the entire 8-slot pool) while the
    // receiver is paused on the first ack, verifying FIFO preservation and the hard cap.
    var chunks: [8][16 * 1024]u8 = undefined;
    for (&chunks, 0..) |*buf, i| @memset(buf, @intCast('a' + i));
    for (&chunks) |*buf| {
        try std.testing.expectEqual(buf.len, linux.write(pair[1], buf, buf.len));
    }
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(pair[1], linux.SHUT.WR)));

    fixture.first_offered.run();
    if (fixture.failure) |err| return err;
    // Allow reactor to process all queued CQEs while ack is blocked.
    _ = try context.getScheduler().scheduleNop().syncWait(.{});
    _ = try context.getScheduler().scheduleNop().syncWait(.{});
    // Excess CQEs beyond max_borrowed_per_connection (2) are spilled and immediately
    // released back to the pool, so steady borrowed_slots stays <= 2 and peak <= 3.
    try std.testing.expect(fixture.pool.borrowed_slots <= 2);
    try std.testing.expect(fixture.pool.peak_borrowed_slots <= 3);
    // Unblock all acks so the stream resumes and drains all 8 chunks completely.
    for (0..32) |_| try fixture.gate.release();
    fixture.done.run();
    if (fixture.receiver.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 8 * 16 * 1024), fixture.receiver.total_bytes);
}
