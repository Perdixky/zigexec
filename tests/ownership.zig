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
    pub fn setValue(self: *@This(), result: anyerror!*const Empty) void {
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
    var o: ex.Connection(@TypeOf(join), *Observer) = undefined;
    ex.connectInto(&o, &join, &r);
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
    pub fn setValue(_: *@This(), _: anyerror!*const Empty) void {}
    pub fn setStopped(_: *@This()) void {}
};
const Noop = struct {
    pub fn run(_: @This()) void {}
};

test "public cleanupOperations with two synchronous connections" {
    var scope: ex.SimpleCountingScope = .{};
    var r: Receiver = .{};
    var s = ex.associate(ex.just(.{}), scope.getToken());
    var s2 = s.clone();
    var a: ex.Connection(@TypeOf(s), *Receiver) = undefined;
    var b: @TypeOf(a) = undefined;
    ex.connectInto(&a, &s, &r);
    ex.connectInto(&b, &s2, &r);
    try t.expect(!s.isEngaged() and !s2.isEngaged());
    s.deinit();
    s2.deinit();
    try t.expectEqual(2, scope.core.count);
    a.start();
    b.start();
    ex.cleanupOperations(.{ &a, &b }, Noop{});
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
                receiver: ex.TypedReceiver(Values, R),
                pub fn start(self: *@This()) void {
                    self.counts.starts += 1;
                    if (self.counts.starts == 3) return self.receiver.setStopped();
                    self.receiver.setValue(&.{});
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
    var op: ex.Connection(Probe, *Receiver) = undefined;
    ex.connectInto(&op, &source, &r);
    try t.expectEqual(null, source.counts);
    source.deinit();
    try t.expectEqualDeep(Counts{ .moves = 1 }, first);
    op.deinit();
    try t.expectEqualDeep(Counts{ .moves = 1, .drops = 1 }, first);

    var second: Counts = .{};
    var wrapped = ex.asSender(Probe{ .counts = &second });
    var raw: ex.meta.OperationOf(@TypeOf(wrapped), *Receiver) = undefined;
    wrapped.connectInto(&raw, &r);
    try t.expectEqual(null, wrapped.inner.counts);
    wrapped.deinit();
    raw.start();
    raw.deinit();
    try t.expectEqualDeep(Counts{ .moves = 1, .starts = 1, .drops = 1 }, second);

    var third: Counts = .{};
    var repeated = ex.asSender(Probe{ .counts = &third }).repeat();
    var loop: ex.Connection(@TypeOf(repeated), *Receiver) = undefined;
    ex.connectInto(&loop, &repeated, &r);
    try t.expectEqualDeep(Counts{ .moves = 1 }, third);
    loop.start();
    ex.cleanupOperation(&loop, Noop{});
    try t.expectEqualDeep(Counts{ .moves = 1, .starts = 3, .drops = 1 }, third);
}

test "a sender without a move hook transfers its permit to an unstarted operation" {
    var sem = try ex.sync.Semaphore.init(1, 1);
    var permit = (try sem.acquireOwnedPermit().syncWait(.{})).?[0];
    var sender = permit.move().hold();
    var receiver: Receiver = .{};
    var op: ex.Connection(@TypeOf(sender), *Receiver) = undefined;
    ex.connectInto(&op, &sender, &receiver);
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
    try t.expectError(error.TimedOut, ex.just(calls.lease()).withTimeout(&ctx, 0).syncWait(.{}));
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

test "move hook runs at relocation but not through transparent forwarding" {
    const Owner = struct {
        pub const owned_value = true;
        moved: *usize,
        dropped: *usize,
        live: bool = true,
        pub fn move(self: *@This()) @This() {
            std.debug.assert(self.live);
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
    const work = ex.justMove(&source).unstoppable();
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

test "by-value receiver moves an owned tuple and connection deinit only retires the operation" {
    const Owner = struct {
        pub const owned_value = true;
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Capture = struct {
        value: ?Owner = null,
        pub fn getEnv(_: *@This()) ex.Env {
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
    var op: ex.Connection(@TypeOf(sender), *Capture) = undefined;
    try t.expectEqual(ex.DeinitKind.sync, ex.meta.deinitKind(@TypeOf(op)));
    ex.connectInto(&op, &sender, &capture);
    op.start();
    op.deinit();
    try t.expectEqual(0, drops);
    capture.value.?.deinit();
    try t.expectEqual(1, drops);
}

test "static teardown waits for an async child before releasing the next child" {
    const Log = struct { order: usize = 0, resume_at: ex.CleanupContinuation = .noop };
    const Local = struct {
        log: *Log,
        digit: usize,
        pub fn deinit(self: *@This()) void {
            self.log.order = self.log.order * 10 + self.digit;
        }
    };
    const Suspended = struct {
        log: *Log,
        pub fn deinitAsync(self: *@This(), after: ex.CleanupContinuation) void {
            self.log.order = self.log.order * 10 + 2;
            self.log.resume_at = after;
        }
    };
    const Root = struct {
        pub const deinit_children = .{"children"};
        deinit_state: ex.DeinitStorage(.{ Suspended, Local }) = .{},
        children: @Tuple(&.{ Suspended, Local }),
        log: *Log,
        pub fn deinit(self: *@This()) void {
            self.log.order = self.log.order * 10 + 1;
        }
    };
    var log: Log = .{};
    var root: Root = .{ .children = .{ .{ .log = &log }, .{ .log = &log, .digit = 3 } }, .log = &log };
    var done: Local = .{ .log = &log, .digit = 4 };
    const After = struct {
        step: *Local,
        pub fn run(self: @This()) void {
            self.step.deinit();
        }
    };
    try t.expectEqual(ex.DeinitKind.async_cleanup, ex.meta.deinitKind(Root));
    try t.expectEqual(0, @sizeOf(ex.DeinitStorage(.{ Local, Local })));
    ex.cleanupOperation(&root, After{ .step = &done });
    try t.expectEqual(12, log.order);
    log.resume_at.run();
    try t.expectEqual(1234, log.order);
}

test "a move hook needs no ownership tag and receives a mutable result through a guard" {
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

test "letValue moves an unmarked owner before cleanup and reuses storage on factory failure" {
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
                receiver: ex.TypedReceiver(Values, R),
                scratch: [2048]u8 = undefined,

                pub fn start(self: *@This()) void {
                    self.receiver.setValue(&self.output);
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
        fn next(retired: *usize, fail: bool, item: ?Owner, bytes: []const u8) !ex.Just(.{[2048]u8}) {
            var owner = item.?;
            defer owner.deinit();
            try t.expectEqual(1, retired.*);
            try t.expectEqual(0, owner.drops.*);
            try t.expectEqualStrings("external", bytes);
            if (fail) return error.FactoryFailed;
            return ex.just(@as([2048]u8, @splat(bytes[0])));
        }
    };
    const Capture = struct {
        pub fn getEnv(_: *@This()) ex.Env {
            return .{};
        }
    };
    for ([_]bool{ false, true }) |fail| {
        var retired: usize = 0;
        var drops: usize = 0;
        const source = Source{ .drops = &drops, .retired = &retired, .bytes = "external" };
        const work = ex.asSender(source).letValue(Factory.next, .{ &retired, fail });
        try t.expect(@sizeOf(@TypeOf(work).Operation(*Capture)) < 3072);
        const result = work.syncWait(.{ .allocator = t.failing_allocator });
        if (fail) try t.expectError(error.FactoryFailed, result) else try t.expectEqual('e', (try result).?[0][0]);
        try t.expectEqual(1, retired);
        try t.expectEqual(1, drops);
    }
}
