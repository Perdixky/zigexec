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
