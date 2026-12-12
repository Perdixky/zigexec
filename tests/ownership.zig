const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;
const Empty = ex.Values(.{});

const Observer = struct {
    inner: *ex.SimpleCountingScope,
    at_join: ?usize = null,
    pub fn getEnv(_: *@This()) ex.Env {
        return .{ .start_scheduler = ex.StartScheduler.init(ex.InlineScheduler{}) };
    }
    pub fn setValue(self: *@This(), _: *const Empty) void {
        self.at_join = self.inner.core.count;
    }
    pub fn setStopped(_: *@This()) void {
        unreachable;
    }
    pub fn setError(_: *@This(), _: anyerror) void {
        unreachable;
    }
};

test "outer join sees wrapped release on unconnected deinit" {
    var outer: ex.SimpleCountingScope = .{};
    defer outer.deinit();
    var inner: ex.SimpleCountingScope = .{};
    defer inner.deinit();
    var nested = ex.associate(ex.associate(ex.just(.{}), inner.getToken()), outer.getToken());
    var r: Observer = .{ .inner = &inner };
    const join = outer.join();
    var o: ex.Connection(@TypeOf(join), *Observer) = undefined;
    ex.connectInto(&o, join, &r);
    o.start();
    try t.expectEqual(null, r.at_join);
    nested.deinit();
    ex.cleanupOperation(&o, ex.CleanupContinuation.noop);
    try t.expectEqual(0, inner.core.count);
    _ = try inner.join().syncWait(.{});
    try t.expectEqual(@as(?usize, 0), r.at_join);
}

test "spawnFuture stopped on closed scope releases associated input" {
    var outer: ex.SimpleCountingScope = .{};
    defer outer.deinit();
    var inner: ex.SimpleCountingScope = .{};
    defer inner.deinit();
    outer.close();
    const fut = try ex.spawnFuture(ex.associate(ex.just(.{}), inner.getToken()), outer.getToken(), .{});
    try t.expectEqual(null, try fut.syncWait(.{}));
    try t.expectEqual(0, inner.core.count);
    _ = try inner.join().syncWait(.{});
}

const UnionSender = struct {
    cleaned: *bool,
    pub const Values = Empty;
    pub fn Operation(comptime R: type) type {
        return union(enum) {
            active: struct { r: R, cleaned: *bool },
            pub fn start(self: *@This()) void {
                self.active.r.setValue(&.{});
            }
            pub fn cleanup(self: *@This(), next: anytype) void {
                self.active.cleaned.* = true;
                next.run();
            }
        };
    }
    pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
        out.* = .{ .active = .{ .r = r, .cleaned = self.cleaned } };
    }
};

test "tagged union operation still gets cleanup" {
    var cleaned = false;
    _ = try ex.asSender(UnionSender{ .cleaned = &cleaned }).syncWait(.{});
    try t.expect(cleaned);
}

const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: *const Empty) void {}
    pub fn setStopped(_: *@This()) void {}
    pub fn setError(_: *@This(), _: anyerror) void {}
};
const Noop = struct {
    pub fn run(_: @This()) void {}
};

test "public cleanupOperations with two synchronous connections" {
    var scope: ex.SimpleCountingScope = .{};
    var r: Receiver = .{};
    const s = ex.associate(ex.just(.{}), scope.getToken());
    const s2 = s.clone();
    var a: ex.Connection(@TypeOf(s), *Receiver) = undefined;
    var b: @TypeOf(a) = undefined;
    ex.connectInto(&a, s, &r);
    ex.connectInto(&b, s2, &r);
    a.start();
    b.start();
    ex.cleanupOperations(.{ &a, &b }, Noop{});
    try t.expectEqual(0, scope.core.count);
    _ = try scope.join().syncWait(.{});
    scope.deinit();
}

const Lease = ex.net.BufferLease;
const Message = ex.net.OwnedMessage(void);
const Counter = struct {
    total: usize = 0,
    bytes: [1]u8 = .{42},

    fn release(ctx: *anyopaque, _: []u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.total += 1;
    }
    fn lease(self: *@This()) Lease {
        return Lease.fromCustom(&self.bytes, 1, self, release);
    }
    fn message(self: *@This()) Message {
        return Message.initWithLease(self.lease(), .{ .payload = &self.bytes });
    }
};

test "channel transfers a lease on admission and releases it once on drain" {
    var ch = try ex.sync.Channel(Lease).init(t.allocator, 1);
    defer ch.deinit();
    var calls: Counter = .{};
    var lease = calls.lease();
    _ = try ch.sendOwned(&lease).syncWait(.{});
    try t.expect(!lease.isOwned());
    lease.release();
    try t.expectEqual(0, calls.total);
    ch.drain();
    try t.expectEqual(1, calls.total);
}

test "canceling a blocked send preserves the lease for a waiting reader or a closed channel" {
    var ch = try ex.sync.Channel(Lease).init(t.allocator, 1);
    defer ch.deinit();
    defer ch.drain();
    var calls: Counter = .{};
    var first = calls.lease();
    var pending = calls.lease();
    defer pending.release();
    _ = (try ch.sendOwned(&first).syncWait(.{})).?;
    // The first branch must wait for capacity. The second wins inline.
    _ = (try ex.whenAny(.{ ch.sendOwned(&pending), ex.just(.{}) }).syncWait(.{})).?;
    try t.expect(pending.isOwned());
    try t.expectEqual(0, calls.total);
    var queued = (try ch.receive().syncWait(.{})).?[0].?;
    queued.release();
    try t.expectEqual(1, calls.total);

    var direct = (try ex.whenAll(.{ ch.receive(), ch.sendOwned(&pending) }).syncWait(.{})).?[0].?;
    try t.expect(!pending.isOwned());
    try t.expect(direct.isOwned());
    ch.close();
    try t.expectError(error.ChannelClosed, ch.sendOwned(&direct).syncWait(.{}));
    try t.expect(direct.isOwned());
    direct.release();
    try t.expectEqual(2, calls.total);
}

test "whenAll drops received owners on peer error or stop and transfers them on success" {
    var ch = try ex.sync.Channel(Message).init(t.allocator, 1);
    defer ch.deinit();
    defer ch.drain();
    var calls: Counter = .{};
    var m = calls.message();
    _ = try ch.sendOwned(&m).syncWait(.{});
    try t.expectError(error.Boom, ex.whenAll(.{ ch.receive(), ex.justError(Empty, error.Boom) }).syncWait(.{}));
    try t.expectEqual(1, calls.total);

    m = calls.message();
    _ = try ch.sendOwned(&m).syncWait(.{});
    try t.expectEqual(null, try ex.whenAll(.{ ch.receive(), ex.justStopped(Empty) }).syncWait(.{}));
    try t.expectEqual(2, calls.total);

    m = calls.message();
    _ = try ch.sendOwned(&m).syncWait(.{});
    var received = (try ex.whenAll(.{ ch.receive(), ex.just(.{}) }).syncWait(.{})).?[0].?;
    try t.expectEqual(2, calls.total);
    try t.expectEqualSlices(u8, &calls.bytes, received.frame.payload);
    received.deinit();
    try t.expectEqual(3, calls.total);
}

test "cleanupSequence keeps two deferred hooks and a large callback alive in order" {
    const Delayed = struct {
        pending: ?ex.CleanupContinuation = null,
        pub fn cleanup(self: *@This(), after: ex.CleanupContinuation) void {
            t.expect(self.pending == null) catch unreachable;
            self.pending = after;
        }
        fn advance(self: *@This()) void {
            const next = self.pending.?;
            self.pending = null;
            next.run();
        }
    };
    const After = struct {
        total: *usize,
        amount: usize,
        pub fn run(self: @This()) void {
            self.total.* += self.amount;
        }
    };
    var a: Delayed = .{};
    var b: Delayed = .{};
    var plain: struct {} = .{};
    var total: usize = 0;
    var seq = ex.cleanupSequence(.{ &a, &plain, &b }, After{ .total = &total, .amount = 42 });
    seq.start();
    try t.expect(a.pending != null and b.pending == null);
    a.advance();
    try t.expect(a.pending == null and b.pending != null);
    try t.expectEqual(0, total);
    b.advance();
    try t.expectEqual(42, total);
}

test "unique completions traverse tagged unions, arrays, error unions and optionals" {
    const Item = union(enum) { empty, data: [2]?Lease };
    const Result = error{Oops}!Item;
    try t.expect(ex.meta.containsOwned(Result));
    try t.expect(!ex.meta.containsOwned(*Result));
    var calls: Counter = .{};
    const payload: Result = .{ .data = .{ calls.lease(), null } };
    const value = ex.just(.{ payload, @as(Result, error.Oops), @as(Item, .empty) });
    try t.expect(@TypeOf(value).one_shot);
    try t.expectError(error.Boom, ex.whenAll(.{ value, ex.justError(Empty, error.Boom) }).syncWait(.{}));
    try t.expectEqual(1, calls.total);
}

test "whenAny discards only the losing lease and drops a canceled winner" {
    var calls: Counter = .{};
    var winner = (try ex.whenAny(.{ ex.just(calls.lease()), ex.just(calls.lease()) }).syncWait(.{})).?[0];
    try t.expectEqual(1, calls.total);
    winner.release();
    try t.expectEqual(2, calls.total);

    const Cancel = struct {
        pub fn call(_: @This(), source: *ex.StopSource) void {
            _ = source.requestStop();
        }
    };
    inline for (.{ false, true }) |prior| {
        var stop: ex.StopSource = .{};
        defer stop.deinit();
        if (prior) _ = stop.requestStop();
        const cancel = ex.just(&stop).then(Cancel, .{});
        const race = ex.whenAny(.{ .winner = ex.just(calls.message()), .cancel = cancel });
        try t.expectEqual(null, try race.syncWait(.{ .stop_token = stop.token() }));
        try t.expectEqual(@as(usize, if (prior) 4 else 3), calls.total);
    }
}

test "a dropped success never leaks from a concrete successor, finishWith or failed scheduler hop" {
    var calls: Counter = .{};
    _ = try ex.just(calls.lease()).letValue(ex.just(.{}), .{}).syncWait(.{});
    try t.expectEqual(1, calls.total);
    _ = try ex.just(calls.lease()).finishWith(ex.just(.{})).syncWait(.{});
    try t.expectEqual(2, calls.total);
    try t.expectError(error.Boom, ex.justError(Empty, error.Boom).finishWith(ex.just(calls.lease())).syncWait(.{}));
    try t.expectEqual(3, calls.total);
    const Scheduler = struct {
        pub fn schedule(_: @This()) ex.JustStopped(.{}) {
            return ex.justStopped(Empty);
        }
    };
    try t.expectEqual(null, try ex.just(calls.lease()).continuesOn(Scheduler{}).syncWait(.{}));
    try t.expectEqual(4, calls.total);
}

test "an unstarted or discarded just owns its unique result until delivery" {
    var calls: Counter = .{};
    var value = ex.just(calls.lease());
    ex.discardSender(&value);
    try t.expectEqual(1, calls.total);

    var ctx: ex.IoUring = undefined;
    try t.expectError(error.TimedOut, ex.just(calls.lease()).withTimeout(&ctx, 0).syncWait(.{}));
    try t.expectEqual(2, calls.total);
    try t.expectError(error.TimedOut, ex.just(calls.lease()).letValue(ex.upstream().withTimeout(&ctx, 0), .{}).syncWait(.{}));
    try t.expectEqual(3, calls.total);
}

test "a future releases its undelivered result but transfers a consumed result" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var calls: Counter = .{};
    const env = ex.Env{ .allocator = t.allocator };
    var abandoned = try ex.spawnFuture(ex.just(calls.lease()), scope.getToken(), env);
    abandoned.deinit();
    try t.expectEqual(1, calls.total);
    const future = try ex.spawnFuture(ex.just(calls.lease()), scope.getToken(), env);
    var lease = (try future.syncWait(.{})).?[0];
    try t.expectEqual(1, calls.total);
    lease.release();
    try t.expectEqual(2, calls.total);
    _ = try scope.join().syncWait(.{});
}

// Turn cancellation into a successful handoff to force a late owned result.
fn lateOwner(calls: *Counter) ex.Sender(@import("support.zig").AwaitStop).UponStopped(recover, .{}).Then(Counter.lease, .{*Counter}) {
    return ex.asSender(@import("support.zig").AwaitStop{}).uponStopped(recover, .{}).then(Counter.lease, .{calls});
}

fn recover() void {}

test "timeout and abandoned in-flight future drain a late successful completion" {
    const Timer = struct {
        pub const Request = struct {
            description: ex.io.Description,
            context: *anyopaque,
            complete: *const fn (*anyopaque, ex.io.Result) void,
        };
        pub fn submit(_: *@This(), req: *Request) void {
            req.complete(req.context, .{ .value = 0 });
        }
        pub fn cancel(_: *@This(), _: *Request) void {}
    };
    var calls: Counter = .{};
    var timer: Timer = .{};
    try t.expectError(error.TimedOut, lateOwner(&calls).withTimeout(&timer, 1000).syncWait(.{}));
    try t.expectEqual(1, calls.total);

    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var future = try ex.spawnFuture(lateOwner(&calls), scope.getToken(), .{ .allocator = t.allocator });
    try t.expectEqual(1, calls.total);
    future.deinit();
    _ = try scope.join().syncWait(.{});
    try t.expectEqual(2, calls.total);
}

test "a failed spawnFuture leaves an unconnected sender with its caller" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var calls: Counter = .{};
    var task = ex.just(calls.lease());
    try t.expectError(error.MissingAllocator, ex.spawnFuture(task, scope.getToken(), .{}));
    try t.expectEqual(0, calls.total);
    ex.discardSender(&task);
    try t.expectEqual(1, calls.total);
    _ = try scope.join().syncWait(.{});
}

test "bulk borrows on each iteration and releases its input if the callback fails" {
    const Inspect = struct {
        pub fn call(_: @This(), i: usize, lease: Lease) !void {
            try t.expect(lease.isOwned());
            if (i == 1) return error.Boom;
        }
    };
    var calls: Counter = .{};
    try t.expectError(error.Boom, ex.just(calls.lease()).bulk(3, Inspect, .{}).syncWait(.{}));
    try t.expectEqual(1, calls.total);
}
