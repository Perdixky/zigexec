const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const operation_contract = ex.protocol.operation;
const traits = ex.protocol.ownership;
const tokens = ex.protocol.stop_token;
const lifetime = ex.execution.cleanup;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const fluent = ex.execution.sender;
const HookSender = @import("support.zig").HookSender;
const t = std.testing;
const Empty = ex.Values(.{});

const Observer = struct {
    inner: *ex.SimpleCountingScope,
    at_join: ?usize = null,
    pub fn getEnv(_: *@This()) environment.Env {
        return .{ .start_scheduler = ex.StartScheduler.init(ex.InlineScheduler{}) };
    }
    pub fn setValue(self: *@This(), result: anyerror!Empty) void {
        _ = result catch unreachable;
        self.at_join = self.inner.core.count;
    }
    pub fn setStopped(_: *@This()) void {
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
    var join = outer.join();
    var o: connections.Connection(@TypeOf(join), *Observer) = undefined;
    connections.connectInto(&o, &join, &r);
    o.start();
    try t.expectEqual(null, r.at_join);
    nested.deinit();
    lifetime.cleanupOperation(&o);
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
                self.active.r.setValue(.{});
            }
            pub fn deinit(self: *@This()) void {
                self.active.cleaned.* = true;
            }
        };
    }
    pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
        out.* = .{ .active = .{ .r = r, .cleaned = self.cleaned } };
    }
};

test "tagged union operation still gets cleanup" {
    var cleaned = false;
    _ = try fluent.asSender(UnionSender{ .cleaned = &cleaned }).syncWait(.{});
    try t.expect(cleaned);
}

const Receiver = struct {
    pub fn getEnv(_: *@This()) environment.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: anyerror!Empty) void {}
    pub fn setStopped(_: *@This()) void {}
};
test "public cleanupOperations with two synchronous connections" {
    var scope: ex.SimpleCountingScope = .{};
    var r: Receiver = .{};
    var s = ex.associate(ex.just(.{}), scope.getToken());
    var s2 = s.clone();
    var a: connections.Connection(@TypeOf(s), *Receiver) = undefined;
    var b: @TypeOf(a) = undefined;
    connections.connectInto(&a, &s, &r);
    connections.connectInto(&b, &s2, &r);
    try t.expect(!s.isEngaged() and !s2.isEngaged());
    s.deinit();
    s2.deinit();
    try t.expectEqual(2, scope.core.count);
    a.start();
    b.start();
    lifetime.cleanupOperations(.{ &a, &b });
    try t.expectEqual(0, scope.core.count);
    _ = try scope.join().syncWait(.{});
    scope.deinit();
}

test "connect consumes a sender once, including through a facade and repeat" {
    const Counts = struct { moves: usize = 0, starts: usize = 0, drops: usize = 0 };
    const Probe = struct {
        counts: ?*Counts,
        pub const Values = Empty;

        pub fn move(self: *@This()) @This() {
            const counts = self.counts.?;
            self.counts = null;
            counts.moves += 1;
            return .{ .counts = counts };
        }
        pub fn deinit(self: *@This()) void {
            if (self.counts) |counts| counts.drops += 1;
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                counts: *Counts,
                receiver: receivers.Receiver(Values, R),
                pub fn start(self: *@This()) void {
                    self.counts.starts += 1;
                    if (self.counts.starts == 3) return self.receiver.setStopped();
                    self.receiver.setValue(.{});
                }
                pub fn deinit(self: *@This()) void {
                    self.counts.drops += 1;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .counts = self.counts.?, .receiver = .init(receiver) };
        }
    };
    var r: Receiver = .{};
    var first: Counts = .{};
    var source = Probe{ .counts = &first };
    var op: connections.Connection(Probe, *Receiver) = undefined;
    connections.connectInto(&op, &source, &r);
    try t.expectEqual(null, source.counts);
    source.deinit();
    try t.expectEqualDeep(Counts{ .moves = 1 }, first);
    op.deinit();
    try t.expectEqualDeep(Counts{ .moves = 1, .drops = 1 }, first);

    var second: Counts = .{};
    var wrapped = fluent.asSender(Probe{ .counts = &second });
    var raw: operation_contract.OperationOf(@TypeOf(wrapped), *Receiver) = undefined;
    wrapped.connectInto(&raw, &r);
    try t.expectEqual(null, wrapped.inner.counts);
    wrapped.deinit();
    raw.start();
    raw.deinit();
    try t.expectEqualDeep(Counts{ .moves = 1, .starts = 1, .drops = 1 }, second);

    var third: Counts = .{};
    var repeated = fluent.asSender(Probe{ .counts = &third }).repeat();
    var loop: connections.Connection(@TypeOf(repeated), *Receiver) = undefined;
    connections.connectInto(&loop, &repeated, &r);
    try t.expectEqualDeep(Counts{ .moves = 1 }, third);
    loop.start();
    lifetime.cleanupOperation(&loop);
    try t.expectEqualDeep(Counts{ .moves = 1, .starts = 3, .drops = 1 }, third);
}

test "a sender without a move hook transfers its permit to an unstarted operation" {
    var sem = try ex.sync.Semaphore.init(1, 1);
    var permit = (try sem.acquireOwnedPermit().syncWait(.{})).?[0];
    var sender = permit.move().hold();
    var receiver: Receiver = .{};
    var op: connections.Connection(@TypeOf(sender), *Receiver) = undefined;
    connections.connectInto(&op, &sender, &receiver);
    try t.expectEqual(0, sem.available);
    op.deinit();
    try t.expectEqual(1, sem.available);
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

test "cleanupOperations waits for two deferred hooks and keeps the receiver alive" {
    const Delayed = struct {
        pending: ?*ex.ScheduleTask = null,
        pub fn deinit(self: *@This()) HookSender(@This()) {
            return .{ .owner = self };
        }
        pub fn submitHook(self: *@This(), after: *ex.ScheduleTask) void {
            t.expect(self.pending == null) catch unreachable;
            self.pending = after;
        }
        fn advance(self: *@This()) void {
            const next = self.pending.?;
            self.pending = null;
            next.run(next);
        }
    };
    const After = struct {
        total: *usize,
        amount: usize,
        pub fn getEnv(_: @This()) environment.Env {
            return .{};
        }
        pub fn setStopped(_: @This()) void {
            unreachable;
        }
        pub fn setValue(self: @This(), result: error{}!Empty) void {
            _ = result catch unreachable;
            self.total.* += self.amount;
        }
    };
    var a: Delayed = .{};
    var b: Delayed = .{};
    var plain: struct {} = .{};
    var total: usize = 0;
    var cleanup = lifetime.cleanupOperations(.{ &a, &plain, &b });
    var seq: connections.Connection(@TypeOf(cleanup), After) = undefined;
    connections.connectInto(&seq, &cleanup, After{ .total = &total, .amount = 42 });
    try t.expect(a.pending == null and b.pending == null);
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
    try t.expect(traits.containsOwned(Result));
    try t.expect(!traits.containsOwned(*Result));
    var calls: Counter = .{};
    const payload: Result = .{ .data = .{ calls.lease(), null } };
    const value = ex.just(.{ payload, @as(Result, error.Oops), @as(Item, .empty) });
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
        pub fn call(_: @This(), source: *tokens.StopSource) void {
            _ = source.requestStop();
        }
    };
    inline for (.{ false, true }) |prior| {
        var stop: tokens.StopSource = .{};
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
    lifetime.discardSender(&value);
    try t.expectEqual(1, calls.total);

    var ctx: ex.IoUring = undefined;
    try t.expectError(error.TimedOut, ex.just(calls.lease()).withTimeout(&ctx, 0).syncWait(.{}));
    try t.expectEqual(2, calls.total);
    try t.expectError(error.TimedOut, ex.just(calls.lease()).withTimeout(&ctx, 0).syncWait(.{}));
    try t.expectEqual(3, calls.total);
}

test "a future releases its undelivered result but transfers a consumed result" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var calls: Counter = .{};
    const env = environment.Env{ .allocator = t.allocator };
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
fn lateOwner(calls: *Counter) fluent.Sender(@import("support.zig").AwaitStop).UponStopped(recover, .{}).Then(Counter.lease, .{*Counter}) {
    return fluent.asSender(@import("support.zig").AwaitStop{}).uponStopped(recover, .{}).then(Counter.lease, .{calls});
}

fn recover() void {}

test "timeout and abandoned in-flight future drain a late successful completion" {
    const Timer = struct {
        pub const withTimeout = ex.time.withTimeout;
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
    lifetime.discardSender(&task);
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
    try t.expectError(error.Boom, ex.just(calls.lease()).bulkUnchunked(ex.sequenced, 3, Inspect, .{}).syncWait(.{}));
    try t.expectEqual(2, calls.total);
}

test "inline cancellation replaces an error and discards a successful lease exactly once" {
    const Visit = struct {
        fn chunk(_: usize, _: usize, _: Lease) void {
            unreachable;
        }
    };
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const env = .{ .stop_token = stop.token(), .allocator = t.failing_allocator };
    var calls: Counter = .{};
    const scheduler = ex.InlineScheduler{};
    try t.expectEqual(null, try ex.justError(Empty, error.Boom).continuesOn(scheduler).syncWait(env));
    try t.expectEqual(null, try ex.just(calls.lease()).continuesOn(scheduler).retire().syncWait(env));
    try t.expectEqual(1, calls.total);
    try t.expectEqual(null, try ex.just(calls.lease()).bulkChunked(ex.sequenced, 3, Visit.chunk, .{}).syncWait(env));
    try t.expectEqual(2, calls.total);
}

test "a custom synchronous hop can reject delivery and discard its input" {
    const Reject = struct {
        calls: *usize,
        fn reject(calls: *usize) error{Rejected}!void {
            calls.* += 1;
            return error.Rejected;
        }
        pub fn schedule(self: @This()) ex.Just(.{}).Then(reject, .{*usize}) {
            return ex.just(.{}).then(reject, .{self.calls});
        }
    };
    var calls: usize = 0;
    var drops: Counter = .{};
    const scheduler = Reject{ .calls = &calls };
    try t.expectError(error.Rejected, ex.just(drops.lease()).continuesOn(scheduler).syncWait(.{}));
    try t.expectError(error.Rejected, ex.justStopped(Empty).continuesOn(scheduler).syncWait(.{}));
    try t.expectEqual(2, calls);
    try t.expectEqual(1, drops.total);
}

test "move hook runs at relocation but not through transparent forwarding" {
    const Owner = struct {
        moved: *usize,
        dropped: *usize,
        live: bool = true,
        pub fn move(self: *@This()) @This() {
            std.safety.assert(self.live);
            self.moved.* += 1;
            const result = self.*;
            self.live = false;
            return result;
        }
        pub fn deinit(self: *@This()) void {
            if (self.live) {
                self.live = false;
                self.dropped.* += 1;
            }
        }
    };
    var moves: usize = 0;
    var drops: usize = 0;
    var source: ex.Values(.{?Owner}) = .{Owner{ .moved = &moves, .dropped = &drops }};
    const work = ex.justMove(&source).unstoppable().continuesOn(ex.InlineScheduler{}).retire();
    try t.expect(!source[0].?.live);
    try t.expectEqual(1, moves);
    var result = (try work.syncWait(.{})).?;
    try t.expectEqual(2, moves);
    try t.expectEqual(0, drops);
    result[0].?.deinit();
    try t.expectEqual(1, drops);
}

test "manual move consumes a handle without a move hook and only the final owner is deinitialized" {
    const Owner = struct {
        drop_count: *usize,
        pub fn deinit(self: *@This()) void {
            self.drop_count.* += 1;
        }
    };
    var drops: usize = 0;
    var slot: ?Owner = .{ .drop_count = &drops };
    const work = ex.sequence(.{ ex.justMove(&slot), ex.just(4) });
    try t.expectEqual(null, slot);
    var result = (try work.syncWait(.{})).?;
    try t.expectEqual(4, result[1]);
    try t.expectEqual(0, drops);
    result[0].?.deinit();
    try t.expectEqual(1, drops);

    const fail = ex.sequence(.{ ex.just(Owner{ .drop_count = &drops }), ex.justError(Empty, error.Failed) });
    try t.expectError(error.Failed, fail.syncWait(.{}));
    try t.expectEqual(2, drops);
}

test "a receiver takes the owned tuple and connection deinit only retires the operation" {
    const Owner = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Capture = struct {
        value: ?Owner = null,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{Owner})) void {
            const values = result catch unreachable;
            self.value = values[0];
        }
        pub fn setStopped(_: *@This()) void {
            unreachable;
        }
    };
    var drops: usize = 0;
    var capture: Capture = .{};
    var sender = ex.just(Owner{ .drops = &drops }).unstoppable();
    var op: connections.Connection(@TypeOf(sender), *Capture) = undefined;
    try t.expect(operation_contract.hasDeinit(@TypeOf(op)) and lifetime.DeinitResult(@TypeOf(op)) == void);
    connections.connectInto(&op, &sender, &capture);
    op.start();
    op.deinit();
    try t.expectEqual(0, drops);
    capture.value.?.deinit();
    try t.expectEqual(1, drops);
}

test "explicit teardown waits for an async child before releasing the next child" {
    const Log = struct { order: usize = 0, resume_at: *ex.ScheduleTask = undefined };
    const Local = struct {
        log: *Log,
        digit: usize,
        pub fn deinit(self: *@This()) void {
            self.log.order = self.log.order * 10 + self.digit;
        }
    };
    const Suspended = struct {
        log: *Log,
        pub fn deinit(self: *@This()) HookSender(@This()) {
            return .{ .owner = self };
        }
        pub fn submitHook(self: *@This(), after: *ex.ScheduleTask) void {
            self.log.order = self.log.order * 10 + 2;
            self.log.resume_at = after;
        }
    };
    const Root = struct {
        const Children = @Tuple(&.{ Suspended, Local });
        children: Children,
        log: *Log,
        pub fn deinit(self: *@This()) lifetime.DeinitAllResult(*Children) {
            self.log.order = self.log.order * 10 + 1;
            return lifetime.cleanupOperations(&self.children);
        }
    };
    var log: Log = .{};
    var root: Root = .{ .children = .{ .{ .log = &log }, .{ .log = &log, .digit = 3 } }, .log = &log };
    var done: Local = .{ .log = &log, .digit = 4 };
    const After = struct {
        step: *Local,
        pub fn getEnv(_: @This()) environment.Env {
            return .{};
        }
        pub fn setStopped(_: @This()) void {
            unreachable;
        }
        pub fn setValue(self: @This(), result: error{}!Empty) void {
            _ = result catch unreachable;
            self.step.deinit();
        }
    };
    try t.expect(ex.protocol.sender.isSender(lifetime.DeinitResult(Root)));
    var cleanup = lifetime.cleanupOperation(&root);
    var seq: connections.Connection(@TypeOf(cleanup), After) = undefined;
    connections.connectInto(&seq, &cleanup, After{ .step = &done });
    try t.expectEqual(0, log.order);
    seq.start();
    try t.expectEqual(12, log.order);
    log.resume_at.run(log.resume_at);
    try t.expectEqual(1234, log.order);
}

test "a guard forwards an owned value without invoking its move hook again" {
    const Handle = struct {
        moves: ?*usize,
        pub fn move(self: *@This()) @This() {
            const out = self.*;
            self.moves.?.* += 1;
            self.moves = null;
            return out;
        }
    };
    var moves: usize = 0;
    var source = Handle{ .moves = &moves };
    const sender = ex.justMove(&source);
    try t.expectEqual(null, source.moves);
    const result = (try sender.unlessStopRequested().syncWait(.{})).?;
    try t.expectEqual(&moves, result[0].moves);
    try t.expectEqual(2, moves);
}

test "a producer clears its owned slot before retire or letValue invokes cleanup" {
    const Owner = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Source = struct {
        drops: *usize,
        retired: *usize,
        bytes: []const u8,
        pub const Values = ex.Values(.{ ?Owner, []const u8 });
        pub fn Operation(comptime R: type) type {
            return struct {
                output: Values,
                retired: *usize,
                receiver: receivers.Receiver(Values, R),
                scratch: [2048]u8 = undefined,

                pub fn start(self: *@This()) void {
                    self.receiver.setValue(ex.execution.ownership.moveValue(&self.output));
                }
                pub fn deinit(self: *@This()) void {
                    if (self.output[0]) |*owner| owner.deinit();
                    self.output = undefined;
                    self.retired.* += 1;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{
                .output = .{ .{ .drops = self.drops }, self.bytes },
                .retired = self.retired,
                .receiver = .init(receiver),
            };
        }
    };
    const Factory = struct {
        fn check(retired: *usize, item: ?Owner, bytes: []const u8) !void {
            var owner = item.?;
            defer owner.deinit();
            try t.expectEqual(1, retired.*);
            try t.expectEqual(0, owner.drops.*);
            try t.expectEqualStrings("external", bytes);
        }
        fn next(retired: *usize, fail: bool, item: ?Owner, bytes: []const u8) !ex.Just(.{[2048]u8}) {
            try check(retired, item, bytes);
            if (fail) return error.FactoryFailed;
            return ex.just(@as([2048]u8, @splat(bytes[0])));
        }
    };
    const Capture = struct {
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
    };
    {
        var retired: usize = 0;
        var drops: usize = 0;
        const source = Source{ .drops = &drops, .retired = &retired, .bytes = "external" };
        const work = fluent.asSender(source).retire().then(Factory.check, .{&retired});
        _ = (try work.syncWait(.{ .allocator = t.failing_allocator })).?;
        try t.expectEqual(1, retired);
        try t.expectEqual(1, drops);
    }
    for ([_]bool{ false, true }) |fail| {
        var retired: usize = 0;
        var drops: usize = 0;
        const source = Source{ .drops = &drops, .retired = &retired, .bytes = "external" };
        const work = fluent.asSender(source).letValue(Factory.next, .{ &retired, fail });
        try t.expect(@sizeOf(@TypeOf(work).Operation(*Capture)) < 3072);
        const result = work.syncWait(.{ .allocator = t.failing_allocator });
        if (fail) try t.expectError(error.FactoryFailed, result) else try t.expectEqual('e', (try result).?[0][0]);
        try t.expectEqual(1, retired);
        try t.expectEqual(1, drops);
    }
}

test "a 64 KiB frame transfers its slice and lease through a join without copying the bytes" {
    const Owned = ex.net.OwnedReceive(void);
    var pool = ex.net.BufferPool.init(t.allocator, .{});
    defer pool.deinit();
    var lease = try pool.acquire(64 * 1024);
    defer lease.release();
    @memset(lease.bytes(), 37);
    const payload = lease.bytes()[4..];
    var frame: Owned = .{ .event = .{ .message = .{ .payload = payload } }, .lease = lease.move() };
    defer frame.deinit();
    const work = ex.whenAll(.{ ex.justMove(&frame).retire().continuesOn(ex.InlineScheduler{}), ex.just(42) });
    var result = (try work.syncWait(.{})).?;
    defer result[0].deinit();
    const received = result[0].frame().?.payload;
    try t.expectEqual(payload.ptr, received.ptr);
    try t.expectEqual(payload.len, received.len);
    try t.expectEqual(37, received[received.len - 1]);
    try t.expectEqual(0, pool.cached_bytes);
    result[0].deinit();
    try t.expectEqual(64 * 1024, pool.cached_bytes);
}

test "safety checks add no storage in unchecked builds" {
    if (comptime @import("builtin").optimize.runtimeSafety()) return;
    const Conn = connections.Connection(@TypeOf(ex.just(.{})), *struct {});
    try t.expectEqual(0, @sizeOf(@FieldType(Conn, "pinned")));
    try t.expectEqual(0, @sizeOf(@FieldType(@FieldType(Conn, "state"), "status")));
    try t.expectEqual(0, @sizeOf(@FieldType(ex.net.BufferLease, "guard")));
    try t.expectEqual(0, @sizeOf(@FieldType(ex.sync.Channel(u8), "pinned")));
    inline for (.{ ex.IoUring, ex.IoUring.Request, ex.IoUring.ProvidedBufferPool, ex.io.Worker }) |T| {
        try t.expectEqual(0, @sizeOf(@FieldType(T, "pinned")));
    }
}

test "then transfers a frame to a fallible consumer" {
    const Handler = struct {
        fn call(input: ex.net.OwnedReceive(void)) !void {
            var frame = input;
            defer frame.deinit();
            try t.expectEqualStrings("scoped", frame.frame().?.payload);
            return error.Rejected;
        }
    };
    var pool = ex.net.BufferPool.init(t.allocator, .{});
    defer pool.deinit();
    var lease = try pool.dupe("scoped");
    defer lease.release();
    var frame: ex.net.OwnedReceive(void) = .{
        .event = .{ .message = .{ .payload = lease.bytes() } },
        .lease = lease.move(),
    };
    defer frame.deinit();
    const work = ex.justMove(&frame).then(Handler.call, .{});
    try t.expectError(error.Rejected, work.syncWait(.{}));
    try t.expectEqual(64, pool.cached_bytes);
}

test "queued frames keep the original payload address and release only the final owner" {
    const Owned = ex.net.OwnedReceive(void);
    var q = try ex.sync.Channel(Owned).init(t.allocator, 1);
    defer q.deinit();
    var counter: Counter = .{};
    var frame: Owned = .{
        .event = .{ .fragment = .{ .payload = &counter.bytes } },
        .lease = counter.lease(),
    };
    defer frame.deinit();
    _ = try q.asyncPush(&frame).syncWait(.{});
    try t.expect(frame.event == .eof);
    try t.expect(!frame.lease.isOwned());
    var item = (try q.asyncPop().syncWait(.{})).?[0];
    defer item.deinit();
    try t.expectEqual(counter.bytes[0..].ptr, item.frame().?.payload.ptr);
    try t.expectEqual(0, counter.total);
    q.close();
    try t.expectError(error.ChannelClosed, q.asyncPush(&item).syncWait(.{}));
    try t.expect(item.lease.isOwned());
    item.deinit();
    try t.expectEqual(1, counter.total);
}

test "a letValue factory explicitly schedules one release per repeated child" {
    const Make = struct {
        fn acquire(counter: *Counter) Lease {
            return counter.lease();
        }
    };
    const Factory = struct {
        counter: *Counter,
        round: usize = 0,
        lease: Lease = undefined,
        const Body = lifetime.OnDeinit(Lease.release).LetValue(ex.Just(.{bool}), .{});
        pub fn call(self: *@This(), lease: Lease) !Body {
            self.lease = lease;
            errdefer self.lease.release();
            try t.expectEqual(self.round, self.counter.total);
            self.round += 1;
            return lifetime.onDeinit(&self.lease, Lease.release).letValue(ex.just(self.round == 3), .{});
        }
    };
    var counter: Counter = .{};
    const work = ex.just(&counter).then(Make.acquire, .{}).letValue(Factory, .{ .counter = &counter });
    try t.expect((try work.repeatUntil().syncWait(.{})) != null);
    try t.expectEqual(3, counter.total);
}
