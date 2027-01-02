const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const HookSender = @import("support.zig").HookSender;
const linux = std.os.linux;
const Loop = ex.IoUring.RecvLoop;

test "an early successful consumer retires the live multishot receive before completing once" {
    const Receiver = struct {
        offers: usize = 0,
        value_completions: usize = 0,
        failure: ?anyerror = null,
        pool: *ex.IoUring.ProvidedBufferPool,
        done: *ex.RunLoop,

        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        pub fn onBytes(self: *@This(), _: []const u8) ex.Just(.{bool}) {
            self.offers += 1;
            return ex.just(.{true});
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch |err| {
                self.failure = err;
                self.complete();
                return;
            };
            self.value_completions += 1;
            self.complete();
        }
        pub fn setStopped(self: *@This()) void {
            self.setValue(error.UnexpectedOuterStop);
        }
        fn complete(self: *@This()) void {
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
        operation: connections.Connection(Loop.Run(*Receiver), *Receiver) = undefined,
        task: ex.ScheduleTask = .{ .run = run },
        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.pool = ex.IoUring.ProvidedBufferPool.init(std.testing.allocator, self.ctx, 3, 2, true) catch |err| {
                self.failure = err;
                return self.done.finish();
            };
            self.receiver = .{ .pool = &self.pool, .done = &self.done };
            const loop = Loop{ .pool = &self.pool, .fd = self.socket };
            var sender = loop.run(&self.receiver);
            connections.connectInto(&self.operation, &sender, &self.receiver);
            self.operation.start();
        }
    };
    const context = try ex.IoUring.init(std.testing.allocator, .{ .entries = 8 });
    defer context.deinit();
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    // Keep the peer open. The stream can only finish through the early completion.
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

        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        const Consumer = @This();
        const Check = struct {
            receiver: *Consumer,
            item: []const u8,
            pub fn call(self: @This()) !bool {
                const offset = self.receiver.total_bytes;
                for (self.item, offset..) |byte, index| {
                    try std.testing.expectEqual(@as(u8, @intCast('a' + index / (16 * 1024))), byte);
                }
                self.receiver.total_bytes += self.item.len;
                return false;
            }
        };
        pub fn onBytes(self: *@This(), item: []const u8) ex.sync.Semaphore.Acquire.Then(Check, .{}) {
            if (self.total_bytes == 0) self.first_offered.finish();
            return self.gate.acquire().then(Check, .{ self, item });
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch |err| {
                self.failure = err;
                self.complete();
                return;
            };
            self.complete();
        }
        pub fn setStopped(self: *@This()) void {
            self.setValue(error.UnexpectedStop);
        }
        fn complete(self: *@This()) void {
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
        operation: connections.Connection(Loop.Run(*Receiver), *Receiver) = undefined,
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
            const loop = Loop{ .pool = &self.pool, .fd = self.socket };
            var sender = loop.run(&self.receiver);
            connections.connectInto(&self.operation, &sender, &self.receiver);
            self.operation.start();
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
    // receiver is paused on the first delivery, verifying FIFO preservation and the hard cap.
    var chunks: [8][16 * 1024]u8 = undefined;
    for (&chunks, 0..) |*buf, i| @memset(buf, @intCast('a' + i));
    for (&chunks) |*buf| {
        try std.testing.expectEqual(buf.len, linux.write(pair[1], buf, buf.len));
    }
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(pair[1], linux.SHUT.WR)));

    fixture.first_offered.run();
    if (fixture.failure) |err| return err;
    // Allow reactor to process all queued CQEs while delivery is blocked.
    _ = try context.getScheduler().scheduleNop().syncWait(.{});
    _ = try context.getScheduler().scheduleNop().syncWait(.{});
    // Excess CQEs beyond max_borrowed_per_connection (2) are spilled and immediately
    // released back to the pool, so steady borrowed_slots stays <= 2 and peak <= 3.
    const Snapshot = struct {
        pool: *ex.IoUring.ProvidedBufferPool,
        pub fn call(self: @This()) !void {
            try std.testing.expect(self.pool.borrowed_slots <= 2);
            try std.testing.expect(self.pool.peak_borrowed_slots <= 3);
        }
    };
    _ = try context.getScheduler().schedule().then(Snapshot, .{&fixture.pool}).syncWait(.{});
    // Unblock all deliveries so the stream resumes and drains all 8 chunks completely.
    for (0..32) |_| try fixture.gate.release();
    fixture.done.run();
    if (fixture.receiver.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 8 * 16 * 1024), fixture.receiver.total_bytes);
}

test "a multishot borrow survives handler cleanup on error, stop and cancellation" {
    const Probe = struct {
        pool: *ex.IoUring.ProvidedBufferPool,
        mode: enum { fail, stop, cancel },
        source: *tokens.StopSource,
        cleanups: usize = 0,
        borrowed_during_cleanup: bool = false,

        const Handler = @This();
        pub fn onBytes(self: *Handler, bytes: []const u8) Delivery {
            return .{ .handler = self, .bytes = bytes };
        }

        const Delivery = struct {
            handler: *Handler,
            bytes: []const u8,
            pub const Values = ex.Values(.{bool});
            pub fn connectInto(self: Delivery, out: anytype, receiver: anytype) void {
                out.* = .{ .spec = self, .receiver = .init(receiver) };
            }
            pub fn Operation(comptime R: type) type {
                return struct {
                    spec: Delivery,
                    receiver: ex.execution.receiver.Receiver(Values, R),
                    pub fn start(self: *@This()) void {
                        switch (self.spec.handler.mode) {
                            .fail => self.receiver.setValue(error.HandlerFailed),
                            .stop => self.receiver.setStopped(),
                            .cancel => {
                                _ = self.spec.handler.source.requestStop();
                                self.receiver.setValue(Values{true});
                            },
                        }
                    }

                    pub fn deinit(self: *@This()) HookSender(@This()) {
                        return .{ .owner = self };
                    }
                    pub fn submitHook(self: *@This(), after: *ex.ScheduleTask) void {
                        self.spec.handler.pool.context.postRetirement(after);
                    }

                    pub fn hookFinished(self: *@This()) void {
                        const handler = self.spec.handler;
                        handler.cleanups += 1;
                        handler.borrowed_during_cleanup = (handler.pool.borrowed_slots != 0 or handler.pool.private_buffers != 0) and
                            std.mem.eql(u8, "x", self.spec.bytes);
                    }
                };
            }
        };
    };

    const context = try ex.IoUring.init(std.testing.allocator, .{ .entries = 8 });
    defer context.deinit();
    var pool = try ex.IoUring.ProvidedBufferPool.init(std.testing.allocator, context, 5, 4, true);
    defer pool.deinit();
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    const loop = Loop{ .pool = &pool, .fd = pair[0] };
    for ([_]@FieldType(Probe, "mode"){ .fail, .stop, .cancel }) |mode| {
        var stop: tokens.StopSource = .{};
        defer stop.deinit();
        var probe = Probe{ .pool = &pool, .mode = mode, .source = &stop };
        try std.testing.expectEqual(1, linux.write(pair[1], "x", 1));
        const result = loop.run(&probe).syncWait(.{ .stop_token = stop.token() });
        if (mode == .fail) try std.testing.expectError(error.HandlerFailed, result) else try std.testing.expectEqual(null, try result);
        try std.testing.expectEqual(1, probe.cleanups);
        try std.testing.expect(probe.borrowed_during_cleanup);
        try std.testing.expectEqual(0, pool.borrowed_slots);
        try std.testing.expectEqual(0, pool.private_buffers);
    }
}
