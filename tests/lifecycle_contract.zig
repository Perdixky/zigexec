const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;

const Empty = ex.Values(.{});

/// Minimal synchronous/controllable I/O backend for timer/timeout contract tests.
const MockTimerBackend = struct {
    pub const Request = struct {
        description: ex.io.Description = .nop,
        context: *anyopaque = undefined,
        complete: *const fn (*anyopaque, ex.io.Result) void = undefined,
        cancellable: bool = false,
    };
    pub fn submit(_: *@This(), req: *Request) void {
        req.complete(req.context, .stopped);
    }
    pub fn cancel(_: *@This(), _: *Request) void {}
};

const AsyncCleanupEnv = struct {
    pool: *ex.ThreadPool,
};

/// Resource-tracking sender verifying the full lifecycle state machine:
/// acquired -> (discarded | connected -> [started -> completed] -> cleanup_started -> cleanup_finished) -> released.
const TrackingLog = struct {
    acquired: std.atomic.Value(usize) = .init(0),
    connected: std.atomic.Value(usize) = .init(0),
    started: std.atomic.Value(usize) = .init(0),
    completed: std.atomic.Value(usize) = .init(0),
    cleanup_started: std.atomic.Value(usize) = .init(0),
    cleanup_finished: std.atomic.Value(usize) = .init(0),
    released: std.atomic.Value(usize) = .init(0),
    discarded: std.atomic.Value(usize) = .init(0),

    fn expectBalanced(self: *const TrackingLog) !void {
        try t.expectEqual(self.acquired.load(.acquire), self.released.load(.acquire));
    }
};

fn makeTrackingSender(log: *TrackingLog, async_pool: ?*ex.ThreadPool) ex.Sender(TrackingSenderImpl) {
    _ = log.acquired.fetchAdd(1, .acq_rel);
    return ex.asSender(TrackingSenderImpl{ .log = log, .async_pool = async_pool, .owned = true });
}

const TrackingSenderImpl = struct {
    log: *TrackingLog,
    async_pool: ?*ex.ThreadPool = null,
    owned: bool = false,
    pub const Values = Empty;

    pub fn deinit(self: *TrackingSenderImpl) void {
        if (!self.owned) return;
        self.owned = false;
        _ = self.log.discarded.fetchAdd(1, .acq_rel);
        _ = self.log.released.fetchAdd(1, .acq_rel);
    }

    pub fn Operation(comptime R: type) type {
        return struct {
            log: *TrackingLog,
            async_pool: ?*ex.ThreadPool,
            owned: bool,
            receiver: ex.TypedReceiver(Values, R),
            cleanup_after: ex.CleanupContinuation = .noop,
            cleanup_task: ex.ScheduleTask = .{ .run = runAsyncCleanup },
            const Op = @This();
            pub const needs_cleanup = true;

            pub fn start(self: *Op) void {
                _ = self.log.started.fetchAdd(1, .acq_rel);
                if (self.receiver.getEnv().stop_token.stopRequested()) {
                    _ = self.log.completed.fetchAdd(1, .acq_rel);
                    return self.receiver.setStopped();
                }
                _ = self.log.completed.fetchAdd(1, .acq_rel);
                self.receiver.setValue(&.{});
            }

            pub fn cleanup(self: *Op, continuation: anytype) void {
                const cont = ex.CleanupContinuation.fromValue(continuation);
                if (!self.owned) return cont.run();
                self.owned = false;
                _ = self.log.cleanup_started.fetchAdd(1, .acq_rel);
                if (self.async_pool) |pool| {
                    self.cleanup_after = cont;
                    pool.getScheduler().submit(&self.cleanup_task) catch unreachable;
                    return;
                }
                _ = self.log.cleanup_finished.fetchAdd(1, .acq_rel);
                _ = self.log.released.fetchAdd(1, .acq_rel);
                cont.run();
            }

            fn runAsyncCleanup(task: *ex.ScheduleTask) void {
                const self: *Op = @fieldParentPtr("cleanup_task", task);
                const after = self.cleanup_after;
                _ = self.log.cleanup_finished.fetchAdd(1, .acq_rel);
                _ = self.log.released.fetchAdd(1, .acq_rel);
                after.run();
            }
        };
    }

    pub fn connectInto(self: TrackingSenderImpl, out: anytype, receiver: anytype) void {
        _ = self.log.connected.fetchAdd(1, .acq_rel);
        out.* = .{
            .log = self.log,
            .async_pool = self.async_pool,
            .owned = self.owned,
            .receiver = .init(receiver),
        };
    }
};

test "whenAll and whenAny await every deferred cleanup around a plain child" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    inline for (.{ ex.whenAll, ex.whenAny }) |combine| {
        var log: TrackingLog = .{};
        const operation = combine(.{
            makeTrackingSender(&log, pool),
            ex.just(.{}),
            makeTrackingSender(&log, pool),
            makeTrackingSender(&log, pool),
        });
        _ = (try operation.syncWait(.{})).?;
        try t.expectEqual(3, log.cleanup_started.load(.acquire));
        try t.expectEqual(3, log.cleanup_finished.load(.acquire));
        try log.expectBalanced();
    }
}

test "lifecycle contract: withTimeout(0) and withOptionalTimeout clean up unstarted associated and tracking senders" {
    var backend: MockTimerBackend = .{};
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();

    const a = ex.associate(ex.just(.{}), scope.getToken());
    try t.expectEqual(@as(usize, 1), scope.core.count);
    try t.expectError(error.TimedOut, a.withTimeout(&backend, 0).syncWait(.{}));
    try t.expectEqual(@as(usize, 0), scope.core.count);
    _ = try scope.join().syncWait(.{});

    // Optional timeout: expired and null branches with async cleanup
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();

    var log_expired: TrackingLog = .{};
    const s1 = makeTrackingSender(&log_expired, pool);
    try t.expectError(error.TimedOut, ex.time.withOptionalTimeout(&backend, s1, 0).syncWait(.{}));
    try log_expired.expectBalanced();
    try t.expectEqual(@as(usize, 0), log_expired.started.load(.acquire));
    try t.expectEqual(@as(usize, 1), log_expired.cleanup_finished.load(.acquire));

    var log_plain: TrackingLog = .{};
    const s2 = makeTrackingSender(&log_plain, pool);
    _ = (try ex.time.withOptionalTimeout(&backend, s2, null).syncWait(.{})).?;
    try log_plain.expectBalanced();
    try t.expectEqual(@as(usize, 1), log_plain.started.load(.acquire));
    try t.expectEqual(@as(usize, 1), log_plain.cleanup_finished.load(.acquire));
}

test "lifecycle contract: finishWith pre-stopped and unstarted clean up both branches" {
    var scope_in: ex.SimpleCountingScope = .{};
    defer scope_in.deinit();
    var scope_out: ex.SimpleCountingScope = .{};
    defer scope_out.deinit();

    var stop: ex.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();

    const a = ex.associate(ex.just(.{}), scope_in.getToken());
    const b = ex.associate(ex.just(@as(i64, 42)), scope_out.getToken());
    try t.expectEqual(@as(?ex.Values(.{i64}), null), try a.finishWith(b).syncWait(.{ .stop_token = stop.token() }));
    try t.expectEqual(@as(usize, 0), scope_in.core.count);
    try t.expectEqual(@as(usize, 0), scope_out.core.count);
    _ = try scope_in.join().syncWait(.{});
    _ = try scope_out.join().syncWait(.{});

    // Never-started finishWith behind a failing upstream
    var log: TrackingLog = .{};
    const task = ex.justError(Empty, error.Boom).letValue(
        makeTrackingSender(&log, null).finishWith(makeTrackingSender(&log, null)),
        .{},
    );
    try t.expectError(error.Boom, task.syncWait(.{}));
    try log.expectBalanced();
    try t.expectEqual(@as(usize, 2), log.acquired.load(.acquire));
    try t.expectEqual(@as(usize, 0), log.started.load(.acquire));
    try t.expectEqual(@as(usize, 2), log.released.load(.acquire));
}

test "lifecycle contract: retire cleans up unstarted child and does not double-clean after execution" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();

    // Upstream fails -> retire never started -> must still release inner association
    const a = ex.associate(ex.just(.{}), scope.getToken());
    try t.expectError(error.Boom, ex.justError(Empty, error.Boom).letValue(a.retire(), .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 0), scope.core.count);
    _ = try scope.join().syncWait(.{});

    // Normal execution with async cleanup -> released exactly once (early retired, outer cleanup is a no-op)
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();

    var log: TrackingLog = .{};
    _ = (try makeTrackingSender(&log, pool).retire().syncWait(.{})).?;
    try log.expectBalanced();
    try t.expectEqual(@as(usize, 1), log.cleanup_started.load(.acquire));
    try t.expectEqual(@as(usize, 1), log.cleanup_finished.load(.acquire));
    try t.expectEqual(@as(usize, 1), log.released.load(.acquire));
}

test "lifecycle contract: nested associate deinit, move, closed outer scope, and clone capability" {
    // 1. Nested associate deinit releases both outer and inner
    {
        var inner: ex.CountingScope = .{};
        defer inner.deinit();
        var outer: ex.CountingScope = .{};
        defer outer.deinit();

        var nested = ex.associate(ex.associate(ex.just(.{}), inner.getToken()), outer.getToken());
        try t.expectEqual(@as(usize, 1), inner.core.count);
        try t.expectEqual(@as(usize, 1), outer.core.count);
        try t.expect(!ex.meta.isCloneable(@TypeOf(nested)));
        nested.deinit();
        try t.expectEqual(@as(usize, 0), outer.core.count);
        try t.expectEqual(@as(usize, 0), inner.core.count);
        _ = try outer.join().syncWait(.{});
        _ = try inner.join().syncWait(.{});
    }

    // 2. Nested associate move transfers ownership; deinit on moved-from leaves inner intact
    {
        var inner: ex.SimpleCountingScope = .{};
        defer inner.deinit();
        var outer: ex.SimpleCountingScope = .{};
        defer outer.deinit();

        var a = ex.associate(ex.associate(ex.just(@as(i64, 9)), inner.getToken()), outer.getToken());
        const b = a.move();
        a.deinit();
        try t.expectEqual(@as(usize, 1), inner.core.count);
        try t.expectEqual(@as(usize, 1), outer.core.count);
        try t.expectEqual(@as(i64, 9), (try b.syncWait(.{})).?[0]);
        try t.expectEqual(@as(usize, 0), outer.core.count);
        try t.expectEqual(@as(usize, 0), inner.core.count);
        _ = try outer.join().syncWait(.{});
        _ = try inner.join().syncWait(.{});
    }

    // 3. Nested associate when outer scope is already closed immediately releases inner
    {
        var inner: ex.CountingScope = .{};
        defer inner.deinit();
        var outer: ex.CountingScope = .{};
        defer outer.deinit();
        outer.close();

        const rejected = ex.associate(ex.associate(ex.just(.{}), inner.getToken()), outer.getToken());
        try t.expect(!rejected.isEngaged());
        try t.expectEqual(@as(usize, 0), inner.core.count);
        try t.expectEqual(@as(?Empty, null), try rejected.syncWait(.{}));
        try t.expectEqual(@as(usize, 0), inner.core.count);
        _ = try inner.join().syncWait(.{});
    }

    // 4. Plain associated sender remains cloneable
    {
        var scope: ex.SimpleCountingScope = .{};
        defer scope.deinit();
        var a = ex.associate(ex.just(@as(i64, 5)), scope.getToken());
        try t.expect(ex.meta.isCloneable(@TypeOf(a)));
        const b = a.clone();
        try t.expectEqual(@as(usize, 2), scope.core.count);
        try t.expectEqual(@as(i64, 5), (try a.syncWait(.{})).?[0]);
        try t.expectEqual(@as(i64, 5), (try b.syncWait(.{})).?[0]);
        try t.expectEqual(@as(usize, 0), scope.core.count);
        _ = try scope.join().syncWait(.{});
    }
}

test "lifecycle contract: Permit.hold releases permit across timeout, finishWith, and unstarted retire" {
    var backend: MockTimerBackend = .{};
    var sem = try ex.sync.Semaphore.init(1, 1);

    // 1. withTimeout(0)
    {
        var p: ex.sync.Semaphore.Permit = undefined;
        const Take = struct {
            out: *ex.sync.Semaphore.Permit,
            pub fn call(self: @This(), ticket: ex.sync.Semaphore.PermitTicket) !void {
                self.out.* = try ticket.take();
            }
        };
        _ = try sem.acquirePermit().then(Take, .{&p}).syncWait(.{});
        try t.expectEqual(@as(usize, 0), sem.available);
        try t.expectError(error.TimedOut, p.hold().withTimeout(&backend, 0).syncWait(.{}));
        try t.expectEqual(@as(usize, 1), sem.available);
    }

    // 2. unstarted retire
    {
        var p: ex.sync.Semaphore.Permit = undefined;
        const Take = struct {
            out: *ex.sync.Semaphore.Permit,
            pub fn call(self: @This(), ticket: ex.sync.Semaphore.PermitTicket) !void {
                self.out.* = try ticket.take();
            }
        };
        _ = try sem.acquirePermit().then(Take, .{&p}).syncWait(.{});
        try t.expectEqual(@as(usize, 0), sem.available);
        try t.expectError(error.Boom, ex.justError(Empty, error.Boom).letValue(p.hold().retire(), .{}).syncWait(.{}));
        try t.expectEqual(@as(usize, 1), sem.available);
    }
}

test "deep async cleanup chain compiles and runs beyond previous 128-byte box limit (depth 12)" {
    const PipeBackend = struct {
        pub const Request = struct {
            description: ex.io.Description = .nop,
            context: *anyopaque = undefined,
            complete: *const fn (*anyopaque, ex.io.Result) void = undefined,
            cancellable: bool = false,
        };
        pub fn submit(_: *@This(), req: *Request) void {
            switch (req.description) {
                .close => |fd| {
                    _ = std.os.linux.close(fd);
                    req.complete(req.context, .{ .value = 0 });
                },
                else => req.complete(req.context, .{ .value = 0 }),
            }
        }
        pub fn cancel(_: *@This(), _: *Request) void {}
    };

    var backend: PipeBackend = .{};
    const chain = ex.io.pipe.open(&backend, .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .letValue(ex.io.pipe.open(&backend, .{}), .{})
        .then(struct {
        pub fn call(_: @This(), _: ex.io.pipe.ReadView(*PipeBackend), _: ex.io.pipe.WriteView(*PipeBackend)) usize {
            return 12;
        }
    }, .{});
    try t.expectEqual(@as(usize, 12), (try chain.syncWait(.{})).?[0]);
}

test "operation layout: WithTimeout and WithOptionalTimeout avoid duplicating target payload" {
    const Big = [65536]u8;
    const Receiver = struct {
        pub fn getEnv(_: *@This()) ex.Env {
            return .{};
        }
        pub fn setValue(_: *@This(), _: anyerror!*const ex.Values(.{Big})) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    var backend: MockTimerBackend = .{};
    const plain = ex.just(@as(Big, undefined));
    const timed = plain.withTimeout(&backend, 1000);
    const opt_timed = ex.time.withOptionalTimeout(&backend, plain, 1000);

    const plain_size = @sizeOf(ex.Connection(@TypeOf(plain), *Receiver));
    const timed_size = @sizeOf(ex.Connection(@TypeOf(timed), *Receiver));
    const opt_size = @sizeOf(ex.Connection(@TypeOf(opt_timed), *Receiver));

    // Previously 3x (197 KiB) and 4x (262 KiB); must now stay within 1x + small fixed overhead.
    try t.expect(timed_size < plain_size + 1024);
    try t.expect(opt_size < plain_size + 1024);
}

test "value traits classify pointers, borrowed structs, borrowed unions, and channel_owned consistently" {
    const BorrowedIntStruct = struct {
        pub const borrowed_result = true;
        id: u64,
    };
    const BorrowedIntUnion = union(enum) {
        pub const borrowed_result = true;
        a: u64,
        b: i32,
    };
    const PlainStruct = struct { x: u32, y: u64 };
    const Owned = ex.net.OwnedMessage(void);

    try t.expect(!ex.meta.containsPointer(BorrowedIntStruct));
    try t.expect(ex.meta.borrowsOperation(BorrowedIntStruct));
    try t.expect(!ex.meta.isIndependent(BorrowedIntStruct));
    try t.expect(!ex.meta.isTransferable(BorrowedIntStruct));

    try t.expect(!ex.meta.containsPointer(BorrowedIntUnion));
    try t.expect(ex.meta.borrowsOperation(BorrowedIntUnion));
    try t.expect(!ex.meta.isIndependent(BorrowedIntUnion));

    try t.expect(ex.meta.containsPointer([]const u8));
    try t.expect(!ex.meta.borrowsOperation([]const u8));
    try t.expect(!ex.meta.isIndependent([]const u8));

    try t.expect(ex.meta.isIndependent(PlainStruct));
    try t.expect(ex.meta.isTransferable(PlainStruct));

    try t.expect(ex.meta.isChannelOwned(Owned));
    try t.expect(ex.meta.isTransferable(Owned));
}

test "Channel.sendOwned transfers ownership only on admission" {
    const Owned = ex.net.OwnedMessage(void);
    const Ch = ex.sync.Channel(Owned);

    var pool = ex.net.BufferPool.init(t.allocator, .{ .max_per_class = 4 });
    defer pool.deinit();

    var ch = try Ch.init(t.allocator, 1);
    defer ch.deinit();
    defer ch.drain();

    var m1 = try Owned.initFromPool(&pool, .{ .payload = "pooled-one" });
    defer m1.deinit();
    try t.expect(m1.isOwned());

    _ = try ch.sendOwned(&m1).syncWait(.{});
    try t.expect(!m1.isOwned());

    // Closed channel leaves caller's item intact
    ch.close();
    var m2 = try Owned.initFromPool(&pool, .{ .payload = "stays-owned" });
    defer m2.deinit();
    try t.expectError(error.ChannelClosed, ch.sendOwned(&m2).syncWait(.{}));
    try t.expect(m2.isOwned());
    try t.expectEqualStrings("stays-owned", m2.frame.payload);

    var received = (try ch.receive().syncWait(.{})).?[0].?;
    try t.expectEqualStrings("pooled-one", received.frame.payload);
    received.deinit();

    // Reusing pool avoids new heap allocation
    var m3 = try Owned.initFromPool(&pool, .{ .payload = "reused-slot" });
    defer m3.deinit();
    try t.expect(pool.reuses.load(.monotonic) >= 1);
}

test "Connection.adopt validates framer config before reserving slot" {
    const linux = std.os.linux;
    var fds: [2]i32 = undefined;
    try t.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    defer _ = linux.close(fds[1]);

    var backend: MockTimerBackend = .{};
    const F = ex.net.framing.ByteStream;
    var conn: ex.net.Preconnection(F).Connection(*MockTimerBackend) = .{};

    // Invalid config (chunk_bytes == 0) must fail without consuming slot or closing fd
    try t.expectError(
        error.InvalidBufferLength,
        conn.adopt(&backend, fds[0], ex.net.framing.byteStream(.{ .chunk_bytes = 0 }), t.allocator),
    );
    // Slot is still free and fd is still valid: valid adopt succeeds
    try conn.adopt(&backend, fds[0], ex.net.framing.byteStream(.{ .chunk_bytes = 64 }), t.allocator);
    _ = try conn.close().syncWait(.{});
}

test "sequence waits for asynchronous cleanup before starting another step or recovering" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const Check = struct {
        fn released(log: *TrackingLog) !void {
            try t.expectEqual(1, log.cleanup_finished.load(.acquire));
            try log.expectBalanced();
        }
        fn fail() !void {
            return error.StepFailed;
        }
        fn recover(log: *TrackingLog, err: anyerror) !void {
            try t.expectEqual(error.StepFailed, err);
            try released(log);
        }
    };
    var first: TrackingLog = .{};
    var second: TrackingLog = .{};
    var skipped: TrackingLog = .{};
    const work = ex.sequence(.{
        makeTrackingSender(&first, pool),
        ex.just(.{}).then(Check.released, .{&first}),
        makeTrackingSender(&second, pool).then(Check.fail, .{}),
        makeTrackingSender(&skipped, pool),
        makeTrackingSender(&skipped, pool),
    });
    _ = (try work.uponError(Check.recover, .{&second}).syncWait(.{})).?;
    try t.expectEqual(0, skipped.connected.load(.acquire));
    try t.expectEqual(2, skipped.discarded.load(.acquire));
    try skipped.expectBalanced();
    try first.expectBalanced();
    try second.expectBalanced();
}

test "sequence and variantSender release pending and connected resources exactly once" {
    const Choice = union(enum) { resource: ex.Sender(TrackingSenderImpl), plain: ex.Just(.{bool}) };
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const Mode = enum { discard, unstarted, stopped, started };
    inline for (.{ Mode.discard, Mode.unstarted, Mode.stopped, Mode.started }) |mode| {
        var log: TrackingLog = .{};
        const first = ex.variantSender(Choice{ .resource = makeTrackingSender(&log, if (mode == .unstarted) null else pool) });
        const last = ex.variantSender(Choice{ .resource = makeTrackingSender(&log, pool) });
        var work = ex.sequence(.{ first, ex.unlessStopRequested(), last });
        switch (mode) {
            .discard => ex.discardSender(&work),
            .unstarted => try t.expectError(error.Boom, ex.justError(Empty, error.Boom).letValue(work, .{}).syncWait(.{})),
            .stopped => {
                var stop: ex.StopSource = .{};
                defer stop.deinit();
                _ = stop.requestStop();
                try t.expectEqual(null, try work.syncWait(.{ .stop_token = stop.token() }));
            },
            .started => try t.expect((try work.syncWait(.{})).?[0] == .resource),
        }
        const connected: usize = switch (mode) {
            .discard => 0,
            .unstarted, .stopped => 1,
            .started => 2,
        };
        try t.expectEqual(connected, log.connected.load(.acquire));
        try t.expectEqual(connected, log.cleanup_finished.load(.acquire));
        try t.expectEqual(2 - connected, log.discarded.load(.acquire));
        try log.expectBalanced();
    }
}

test "unlessStopRequested cleans an eagerly connected child when cancellation precedes start" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    var log: TrackingLog = .{};
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const work = makeTrackingSender(&log, pool).unlessStopRequested();
    try t.expectEqual(null, try work.syncWait(.{ .stop_token = stop.token() }));
    try t.expectEqual(1, log.connected.load(.acquire));
    try t.expectEqual(0, log.started.load(.acquire));
    try t.expectEqual(1, log.cleanup_finished.load(.acquire));
    try log.expectBalanced();
}

test "sequence clears the original start scheduler after asynchronous cleanup" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    var log: TrackingLog = .{};
    const work = ex.sequence(.{ makeTrackingSender(&log, pool), ex.readEnv() });
    const env = (try work.syncWait(.{ .allocator = t.allocator })).?[0];
    try t.expectEqual(null, env.start_scheduler);
    try t.expectEqual(t.allocator, env.allocator.?);
    try log.expectBalanced();
}

test "letValue retains moved arguments across asynchronous retirement and cleans only the active child" {
    const Factory = struct {
        fn next(log: *TrackingLog, next_log: *TrackingLog, pool: *ex.ThreadPool, fail: bool, bytes: []const u8) !ex.Sender(TrackingSenderImpl) {
            try t.expectEqual(1, log.cleanup_finished.load(.acquire));
            try t.expectEqualStrings("external", bytes);
            if (fail) return error.FactoryFailed;
            return makeTrackingSender(next_log, pool);
        }
        fn input() []const u8 {
            return "external";
        }
    };
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    for ([_]bool{ true, false }) |fail| {
        var log: TrackingLog = .{};
        var next_log: TrackingLog = .{};
        const work = makeTrackingSender(&log, pool)
            .then(Factory.input, .{})
            .letValue(Factory.next, .{ &log, &next_log, pool, fail });
        const result = work.syncWait(.{});
        if (fail) try t.expectError(error.FactoryFailed, result) else try t.expect((try result) != null);
        try log.expectBalanced();
        try next_log.expectBalanced();
        try t.expectEqual(1, log.cleanup_finished.load(.acquire));
        try t.expectEqual(@intFromBool(!fail), next_log.cleanup_finished.load(.acquire));
    }
}
