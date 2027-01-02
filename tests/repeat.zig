const std = @import("std");
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const environment = ex.protocol.environment;
const operation_contract = ex.protocol.operation;
const tokens = ex.protocol.stop_token;
const lifetime = ex.execution.cleanup;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const fluent = ex.execution.sender;
const HookSender = @import("support.zig").HookSender;
const t = std.testing;
const support = @import("support.zig");

test "repeatUntil amortizes trampoline hops across synchronous rounds" {
    const Tick = struct {
        count: *usize,
        pub fn call(self: @This()) bool {
            self.count.* += 1;
            return self.count.* == 1000;
        }
    };
    const rounds = 1000;
    var count: usize = 0;
    const task = ex.just(.{}).then(Tick, .{&count}).repeatUntil();
    const before = ex.TrampolineScheduler.submissions();
    try t.expect((try task.syncWait(.{ .allocator = t.allocator })) != null);
    const hops = ex.TrampolineScheduler.submissions() - before;
    try t.expectEqual(rounds, count);
    // Every round still runs, but a synchronous round is consumed by the
    // execute() frame that started it, so hops grow with the budget rather
    // than with the round count.
    const budget = ex.getRepeatInlineRounds();
    try t.expect(hops <= rounds / budget + 2);
    try t.expect(hops < rounds / 4);
}

test "repeat reuses an ordinary operation without a hook or marker" {
    const Plain = struct {
        state: *State,
        const State = struct { connects: usize = 0, starts: usize = 0 };
        pub const Values = ex.Values(.{bool});

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                state: *State,
                started: bool = false,
                pub fn start(self: *@This()) void {
                    self.state.starts += 1;
                    if (self.state.starts == 2 and !self.started) return self.receiver.setValue(error.LostState);
                    const done = self.started;
                    self.started = true;
                    self.receiver.setValue(Values{done});
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            self.state.connects += 1;
            out.* = .{ .receiver = .init(receiver), .state = self.state };
        }
    };
    var state: Plain.State = .{};
    const sender = fluent.asSender(Plain{ .state = &state }).repeatUntil();
    try t.expect((try sender.syncWait(.{})) != null);
    try t.expectEqual(1, state.connects);
    try t.expectEqual(2, state.starts);

    // A forwarding adaptor with nothing to release must not make retire
    // tear down the child and reconnect it before the second start.
    state = .{};
    const wrapped = fluent.asSender(Plain{ .state = &state }).then(struct {
        fn identity(value: bool) bool {
            return value;
        }
    }.identity, .{}).retire().repeatUntil();
    try t.expect((try wrapped.syncWait(.{})) != null);
    try t.expectEqual(1, state.connects);
    try t.expectEqual(2, state.starts);
}

test "reset without deinit advances only between starts" {
    const Count = struct {
        state: *State,
        const State = struct { starts: usize = 0, resets: usize = 0 };
        pub const Values = ex.Values(.{bool});
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                state: *State,
                pub fn start(self: *@This()) void {
                    if (self.state.starts != self.state.resets) return self.receiver.setValue(error.BadResetOrder);
                    self.state.starts += 1;
                    self.receiver.setValue(Values{self.state.starts == 3});
                }
                pub fn reset(self: *@This()) void {
                    self.state.resets += 1;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .state = self.state };
        }
    };
    var state: Count.State = .{};
    const sender = fluent.asSender(Count{ .state = &state }).repeatUntil();
    try t.expect((try sender.syncWait(.{})) != null);
    try t.expectEqual(3, state.starts);
    try t.expectEqual(2, state.resets);
}

test "a deinit hook alone preserves the connection across repeat rounds" {
    const Probe = struct {
        state: *State,
        const State = struct { connects: usize = 0, starts: usize = 0, deinits: usize = 0 };
        pub const Values = ex.Values(.{});

        pub fn Operation(comptime R: type) type {
            return struct {
                state: *State,
                receiver: receivers.Receiver(Values, R),
                pub fn start(self: *@This()) void {
                    self.state.starts += 1;
                    if (self.state.starts == 8) return self.receiver.setValue(error.Finished);
                    self.receiver.setValue(.{});
                }
                pub fn deinit(self: *@This()) void {
                    self.state.deinits += 1;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            self.state.connects += 1;
            out.* = .{ .state = self.state, .receiver = .init(receiver) };
        }
    };
    var state: Probe.State = .{};
    const sender = fluent.asSender(Probe{ .state = &state }).repeat();
    try t.expectError(error.Finished, sender.syncWait(.{}));
    try t.expectEqual(1, state.connects);
    try t.expectEqual(8, state.starts);
    try t.expectEqual(1, state.deinits);
}

test "repeat resets fixed children and runs final cleanup just once" {
    const Probe = struct {
        state: *State,
        pub const Values = ex.Values(.{bool});
        const State = struct {
            connects: usize = 0,
            starts: usize = 0,
            resets: usize = 0,
            cleanups: usize = 0,
            stop: ?*tokens.StopSource = null,
        };
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            self.state.connects += 1;
            out.* = .{ .state = self.state, .receiver = .init(receiver), .active = false };
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                state: *State,
                receiver: receivers.Receiver(Values, R),
                active: bool,
                pub fn start(self: *@This()) void {
                    std.safety.assert(!self.active);
                    self.active = true;
                    self.state.starts += 1;
                    if (self.state.stop) |source| _ = source.requestStop();
                    self.receiver.setValue(.{self.state.starts == 17});
                }
                pub fn reset(self: *@This()) void {
                    std.safety.assert(self.active);
                    self.active = false;
                    self.state.resets += 1;
                }
                pub fn deinit(self: *@This()) void {
                    self.state.cleanups += 1;
                }
            };
        }
    };

    var state: Probe.State = .{};
    const probe = fluent.asSender(Probe{ .state = &state });
    const Choice = union(enum) { a: @TypeOf(probe), b: @TypeOf(ex.just(false)) };
    inline for (.{ probe, ex.whenAll(.{ ex.just(.{}), probe }), ex.whenAny(.{ probe, ex.just(false) }), ex.variantSender(Choice{ .a = probe }) }) |body| {
        state = .{};
        try t.expect((try body.repeatUntil().syncWait(.{})) != null);
        try t.expectEqual(1, state.connects);
        try t.expectEqual(17, state.starts);
        try t.expectEqual(16, state.resets);
        try t.expectEqual(1, state.cleanups);
    }
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    state = .{ .stop = &stop };
    try t.expectEqual(null, try probe.repeatUntil().syncWait(.{ .stop_token = stop.token() }));
    try t.expectEqual(1, state.starts);
    try t.expectEqual(0, state.resets);
    try t.expectEqual(1, state.cleanups);
}

test "repeat reconstructs the first step after a sequence replaced it" {
    const Rounds = struct {
        fn done(count: *usize) bool {
            count.* += 1;
            return count.* == 2;
        }
    };
    var count: usize = 0;
    const body = ex.sequenceLast(.{ ex.just(.{}), ex.just(.{}).then(Rounds.done, .{&count}) });
    try t.expect((try body.repeatUntil().syncWait(.{})) != null);
    try t.expectEqual(2, count);
}

test "repeat returns moved permits between rounds" {
    const Rounds = struct {
        fn ignore(count: *usize, value: ex.sync.Semaphore.Permit) bool {
            var permit = value;
            defer permit.release();
            count.* += 1;
            return count.* == 2;
        }
    };
    // Two permits turn a missing release into a count mismatch instead of a hang.
    var sem = try ex.sync.Semaphore.init(2, 2);
    var count: usize = 0;
    const body = sem.acquirePermit().then(Rounds.ignore, .{&count});
    try t.expect((try body.repeatUntil().syncWait(.{})) != null);
    try t.expectEqual(2, count);
    try t.expectEqual(2, sem.available);
}

test "repeat releases a scoped channel and its buffer between rounds" {
    const Rounds = struct {
        fn fill(count: *usize, value: ex.sync.Channel(u8)) !bool {
            var channel = value;
            defer channel.deinit();
            try channel.tryPush(1);
            count.* += 1;
            return count.* == 3;
        }
    };
    var count: usize = 0;
    const body = ex.sync.channel(u8, .{ .capacity = 1 }).then(Rounds.fill, .{&count});
    try t.expect((try body.repeatUntil().syncWait(.{ .allocator = t.allocator })) != null);
    try t.expectEqual(3, count);
}

test "repeat budget tunes how many synchronous rounds share one hop" {
    const rounds = 256;
    const Tick = struct {
        count: *usize,
        pub fn call(self: @This()) bool {
            self.count.* += 1;
            return self.count.* == rounds;
        }
    };
    const previous = ex.getRepeatInlineRounds();
    defer ex.setRepeatInlineRounds(previous);
    for ([_]usize{ 0, 1, 8, 64, 256 }) |budget| {
        ex.setRepeatInlineRounds(budget);
        try t.expectEqual(budget, ex.getRepeatInlineRounds());
        var count: usize = 0;
        const task = ex.just(.{}).then(Tick, .{&count}).repeatUntil();
        const before = ex.TrampolineScheduler.submissions();
        try t.expect((try task.syncWait(.{ .allocator = t.allocator })) != null);
        const hops = ex.TrampolineScheduler.submissions() - before;
        // Every round still runs; only how many share a trampoline frame moves.
        try t.expectEqual(rounds, count);
        if (comptime @import("builtin").optimize.runtimeSafety()) try t.expectEqual(rounds / @max(budget, 1), hops) else try t.expectEqual(0, hops);
    }
}

test "repeatUntil performs many inline iterations without recursive stack growth" {
    const Tick = struct {
        count: *usize,
        pub fn call(self: @This()) bool {
            self.count.* += 1;
            return self.count.* == 100_000;
        }
    };
    var count: usize = 0;
    const task = ex.just(.{}).then(Tick, .{&count}).repeatUntil();
    try t.expectEqual(ex.Values(.{}), @TypeOf(task).Values);
    try t.expect((try task.syncWait(.{ .allocator = std.testing.allocator })) != null);
    try t.expectEqual(100_000, count);
}

test "repeat checks cancellation between inline effects and before the first" {
    const Tick = struct {
        count: *usize,
        stop: *tokens.StopSource,
        pub fn call(self: @This()) void {
            self.count.* += 1;
            if (self.count.* == 100) _ = self.stop.requestStop();
        }
    };
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var count: usize = 0;
    const task = ex.just(.{}).then(Tick, .{ &count, &stop }).repeat().withStopToken(stop.token());
    try t.expect((try task.syncWait(.{ .allocator = std.testing.allocator })) == null);
    try t.expectEqual(100, count);
    try t.expect((try task.syncWait(.{ .allocator = std.testing.allocator })) == null);
    try t.expectEqual(100, count);
}

test "repetition stops immediately on errors or stopped and is lazy" {
    const Fail = struct {
        count: *usize,
        pub fn call(self: @This()) error{Finished}!void {
            self.count.* += 1;
            if (self.count.* == 10) return error.Finished;
        }
    };
    var count: usize = 0;
    const task = ex.just(.{}).then(Fail, .{&count}).repeat();
    try t.expectEqual(0, count);
    try t.expectError(error.Finished, task.syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectEqual(10, count);
    try t.expectEqual(null, try ex.justStopped(ex.Values(.{})).repeat().syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectEqual(null, try ex.justStopped(ex.Values(.{bool})).repeatUntil().syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectError(error.Failed, ex.justError(ex.Values(.{bool}), error.Failed).repeatUntil().syncWait(.{ .allocator = std.testing.allocator }));
}

test "asynchronous repeats hand off drain ownership across completion threads" {
    const Tick = struct {
        count: *usize,
        pub fn call(self: @This(), allocator: std.mem.Allocator) !bool {
            try t.expectEqual(t.allocator.ptr, allocator.ptr);
            self.count.* += 1;
            return self.count.* == 10_000;
        }
    };
    const pool = try ex.ThreadPool.init(t.allocator, 4);
    defer pool.deinit();
    var count: usize = 0;
    const task = ex.readAllocator().startsOn(pool.getScheduler()).then(Tick, .{&count}).repeatUntil();
    try t.expect((try task.syncWait(.{ .allocator = t.allocator })) != null);
    try t.expectEqual(10_000, count);
}

test "repeat reuses the child and waits for its one final asynchronous cleanup" {
    const DeferredCleanup = struct {
        state: *State,
        pub const Values = ex.Values(.{bool});
        const State = struct {
            starts: usize = 0,
            cleanups: usize = 0,
            entered: support.Event = .{},
            release: support.Event = .{},
            thread: ?std.Thread = null,
            cleaned: std.atomic.Value(bool) = .init(false),
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                state: *State,
                receiver: receivers.Receiver(Values, R),
                pub fn start(self: *@This()) void {
                    const state = self.state;
                    state.starts += 1;
                    if (state.starts == 1) return self.receiver.setValue(Values{false});
                    state.thread = std.Thread.spawn(.{}, complete, .{self}) catch @panic("thread spawn failed");
                    // Completion has entered cleanup on another thread, but
                    // cannot finish detaching the child until the test allows it.
                    state.entered.wait();
                }
                fn complete(self: *@This()) void {
                    self.receiver.setValue(Values{true});
                }
                pub fn deinit(self: *@This()) HookSender(@This()) {
                    return .{ .owner = self };
                }
                pub fn submitHook(self: *@This(), continuation: *ex.ScheduleTask) void {
                    const state = self.state;
                    state.cleanups += 1;
                    // A spurious first-round cleanup must fail the count, not deadlock the test.
                    if (state.starts == 1) return continuation.run(continuation);
                    state.entered.set();
                    state.release.wait();
                    state.cleaned.store(true, .release);
                    continuation.run(continuation);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .state = self.state, .receiver = .init(receiver) };
        }
    };
    const Receiver = struct {
        done: std.atomic.Value(bool) = .init(false),
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch @panic("unexpected error");
            self.done.store(true, .release);
        }
        pub fn setStopped(_: *@This()) void {
            @panic("unexpected stop");
        }
    };
    var state: DeferredCleanup.State = .{};
    var receiver: Receiver = .{};
    var sender = fluent.asSender(DeferredCleanup{ .state = &state }).repeatUntil();
    var op: operation_contract.OperationOf(@TypeOf(sender), *Receiver) = undefined;
    sender.connectInto(&op, &receiver);
    op.start();
    const premature = receiver.done.load(.acquire);
    // Always release and join, even when the regression is present.
    state.release.set();
    state.thread.?.join();
    try t.expectEqual(2, state.starts);
    try t.expectEqual(1, state.cleanups);
    try t.expect(!premature);
    try t.expect(state.cleaned.load(.acquire));
    try t.expect(receiver.done.load(.acquire));
}

test "repeatUntil supports deferred expression composition" {
    const Tick = struct {
        count: *usize,
        pub fn call(self: @This(), limit: usize) bool {
            self.count.* += 1;
            return self.count.* == limit;
        }
    };
    var count: usize = 0;
    const task = ex.just(@as(usize, 12)).then(Tick, .{&count}).repeatUntil();
    try t.expect((try task.syncWait(.{ .allocator = std.testing.allocator })) != null);
    try t.expectEqual(12, count);
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expectEqual(null, try ex.just(.{}).repeat().withStopToken(stop.token()).syncWait(.{ .allocator = std.testing.allocator }));
}

test "terminal completion can destroy the repeating connection" {
    var task = ex.just(true).repeatUntil();
    const Receiver = struct {
        const Op = connections.Connection(@TypeOf(task), *@This());
        operation: *Op,
        done: bool = false,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected error");
            };
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            t.allocator.destroy(self.operation);
            self.done = true;
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stop");
        }
    };
    const Op = Receiver.Op;
    const operation = try t.allocator.create(Op);
    var receiver: Receiver = .{ .operation = operation };
    connections.connectInto(operation, &task, &receiver);
    operation.start();
    try t.expect(receiver.done);
}

test "cancellation reaches an asynchronous effect already waiting for stop" {
    const Cancel = struct {
        source: *tokens.StopSource,
        pub fn call(self: @This()) void {
            _ = self.source.requestStop();
        }
    };
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    const task = ex.whenAll(.{
        fluent.asSender(support.AwaitStop{}).repeat().withStopToken(stop.token()),
        ex.just(.{}).then(Cancel, .{&stop}),
    });
    try t.expect((try task.syncWait(.{ .allocator = std.testing.allocator })) == null);
}

test "asynchronous completion may destroy a repeating connection" {
    const pool = try ex.ThreadPool.init(t.allocator, 2);
    defer pool.deinit();
    var task = ex.just(true).startsOn(pool.getScheduler()).repeatUntil();
    const Receiver = struct {
        const Op = connections.Connection(@TypeOf(task), *@This());
        operation: *Op,
        done: support.Event = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected error");
            };
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            t.allocator.destroy(self.operation);
            self.done.set();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stop");
        }
    };
    const Op = Receiver.Op;
    const operation = try t.allocator.create(Op);
    var receiver: Receiver = .{ .operation = operation };
    connections.connectInto(operation, &task, &receiver);
    operation.start();
    receiver.done.wait();
}

test "nested repeats share a trampoline and reuse children safely while queued" {
    const Inner = struct {
        count: *usize,
        pub fn call(self: @This()) bool {
            self.count.* += 1;
            return self.count.* % 100 == 0;
        }
    };
    const Outer = struct {
        count: *usize,
        pub fn call(self: @This()) bool {
            self.count.* += 1;
            return self.count.* == 1000;
        }
    };
    var inner: usize = 0;
    var outer: usize = 0;
    const task = ex.just(.{}).then(Inner, .{&inner}).repeatUntil().then(Outer, .{&outer}).repeatUntil();
    // Force every nested submission to defer until its caller returns.
    try t.expect((try task.startsOn(ex.TrampolineScheduler{ .max_depth = 1 }).syncWait(.{})) != null);
    try t.expectEqual(100_000, inner);
    try t.expectEqual(1000, outer);
}

const CleanupProbe = struct {
    state: *State,
    pub const Values = ex.Values(.{bool});
    const State = struct {
        connected: usize = 0,
        started: usize = 0,
        cleaned: usize = 0,
        terminal: enum { value, err, stopped } = .value,
        allocator: ?std.mem.Allocator = null,
    };
    pub fn Operation(comptime R: type) type {
        return struct {
            state: *State,
            receiver: receivers.Receiver(Values, R),
            output: Values = .{false},
            pub fn start(self: *@This()) void {
                const env_alloc = self.receiver.getEnv().allocator;
                std.safety.assert((env_alloc == null) == (self.state.allocator == null));
                self.state.started += 1;
                if (self.state.started == 32) {
                    switch (self.state.terminal) {
                        .value => self.output = .{true},
                        .err => return self.receiver.setValue(error.Finished),
                        .stopped => return self.receiver.setStopped(),
                    }
                }
                self.receiver.setValue(self.output);
            }
            pub fn deinit(self: *@This()) void {
                self.state.cleaned += 1;
                self.output = undefined; // repeat must already have copied the condition.
            }
        };
    }
    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        std.safety.assert(self.state.connected == self.state.cleaned);
        self.state.connected += 1;
        out.* = .{ .state = self.state, .receiver = .init(receiver) };
    }
};

test "repeat forwards the environment and runs synchronous cleanup once before terminal delivery" {
    const Receiver = struct {
        state: *CleanupProbe.State,
        done: bool = false,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .allocator = self.state.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch |err| {
                std.safety.assert(self.state.terminal == .err and err == error.Finished);
                self.finish();
                return;
            };
            std.safety.assert(self.state.terminal == .value);
            self.finish();
        }
        pub fn setStopped(self: *@This()) void {
            std.safety.assert(self.state.terminal == .stopped);
            self.finish();
        }
        fn finish(self: *@This()) void {
            std.safety.assert(self.state.cleaned == 1);
            self.done = true;
        }
    };
    for ([_]?std.mem.Allocator{ null, t.allocator }) |allocator| {
        inline for (.{ .value, .err, .stopped }) |terminal| {
            var state: CleanupProbe.State = .{ .terminal = terminal, .allocator = allocator };
            var receiver: Receiver = .{ .state = &state };
            var sender = fluent.asSender(CleanupProbe{ .state = &state }).repeatUntil()
                .startsOn(ex.TrampolineScheduler{ .max_depth = 1 });
            // Raw connection: repeat must work without installing any Scope.
            var op: operation_contract.OperationOf(@TypeOf(sender), *Receiver) = undefined;
            sender.connectInto(&op, &receiver);
            try t.expectEqual(1, state.connected);
            try t.expectEqual(0, state.started);
            op.start();
            try t.expect(receiver.done);
            try t.expectEqual(32, state.started);
            try t.expectEqual(1, state.connected);
            try t.expectEqual(1, state.cleaned);
        }
    }
}

test "repeat cleans the connected child when trampoline cancels before its first start" {
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    var state: CleanupProbe.State = .{};
    const sender = fluent.asSender(CleanupProbe{ .state = &state }).repeatUntil();
    try t.expectEqual(null, try sender.syncWait(.{ .stop_token = stop.token() }));
    try t.expectEqual(1, state.connected);
    try t.expectEqual(1, state.cleaned);
    try t.expectEqual(0, state.started);
}

test "repeat waits for each asynchronous reset and checks cancellation again" {
    const State = struct {
        starts: usize = 0,
        cleanups: usize = 0,
        pending: ?*ex.ScheduleTask = null,

        fn advance(self: *@This()) void {
            const after = self.pending.?;
            self.pending = null;
            after.run(after);
        }
    };
    const Deferred = struct {
        state: *State,
        pub const Values = ex.Values(.{bool});
        pub const CompletionBehavior = struct {
            pub const timing = .synchronous;
            pub const affinity = .same_thread;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                state: *State,
                receiver: receivers.Receiver(Values, R),
                pub fn start(self: *@This()) void {
                    self.state.starts += 1;
                    self.receiver.setValue(.{self.state.starts == 2});
                }
                pub fn reset(self: *@This()) HookSender(@This()) {
                    return .{ .owner = self };
                }
                pub fn submitHook(self: *@This(), after: *ex.ScheduleTask) void {
                    std.safety.assert(self.state.pending == null);
                    self.state.pending = after;
                }
                pub fn deinit(self: *@This()) void {
                    self.state.cleanups += 1;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .state = self.state, .receiver = .init(receiver) };
        }
        fn both(a: bool, b: bool) bool {
            return a and b;
        }
    };
    const Receiver = struct {
        token: tokens.StopToken,
        success: ?bool = null,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(self: *@This(), result: error{}!support.Empty) void {
            _ = result catch unreachable;
            self.success = true;
        }
        pub fn setStopped(self: *@This()) void {
            self.success = false;
        }
    };
    for ([_]bool{ false, true }) |cancel| {
        var a: State = .{};
        var b: State = .{};
        var stop: tokens.StopSource = .{};
        defer stop.deinit();
        var work = ex.whenAll(.{ Deferred{ .state = &a }, Deferred{ .state = &b } }).then(Deferred.both, .{}).repeatUntil();
        try t.expectEqual(.unknown, behavior.affinity(@TypeOf(work), environment.Env));
        var receiver: Receiver = .{ .token = stop.token() };
        var op: connections.Connection(@TypeOf(work), *Receiver) = undefined;
        connections.connectInto(&op, &work, &receiver);
        op.start();
        try t.expect(a.pending != null and b.pending == null);
        a.advance();
        try t.expect(a.pending == null and b.pending != null);
        try t.expect(receiver.success == null);
        try t.expectEqual(1, a.starts);
        if (cancel) _ = stop.requestStop();
        b.advance();
        try t.expectEqual(!cancel, receiver.success.?);
        lifetime.cleanupOperation(&op);
        for ([_]State{ a, b }) |state| {
            try t.expectEqual(@as(usize, if (cancel) 1 else 2), state.starts);
            try t.expectEqual(1, state.cleanups);
        }
    }
}

const LoopResult = struct {
    done: bool = false,
    err: ?anyerror = null,

    pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(self: *@This(), result: anyerror!support.Empty) void {
        std.safety.assert(!self.done);
        _ = result catch |err| {
            self.err = err;
        };
        self.done = true;
    }
    pub fn setStopped(_: *@This()) void {
        @panic("unexpected stop");
    }
};

test "repeat skips the trampoline even when a later submit fails inline" {
    var loop: ex.RunLoop = .{};
    var work = loop.getScheduler().schedule().repeat();
    var r: LoopResult = .{};
    var op: connections.Connection(@TypeOf(work), *LoopResult) = undefined;
    try t.expect(@TypeOf(op.child.task) == void);
    try t.expect(@TypeOf(op.child.phase) != void);
    try t.expect(!behavior.ChannelOf(@TypeOf(work), environment.UnstoppableEnv, .value).reachable);
    connections.connectInto(&op, &work, &r);
    defer lifetime.cleanupOperation(&op);
    const before = ex.TrampolineScheduler.submissions();
    op.start();
    try t.expect(!r.done);
    loop.finish();
    loop.run();
    try t.expectEqual(error.SchedulerStopped, r.err.?);
    try t.expectEqual(before, ex.TrampolineScheduler.submissions());
}

test "late completion bypasses both the trampoline and the start handoff" {
    inline for (.{ behavior.Timing.deferred, behavior.Timing.asynchronous }) |timing_kind| {
        const Round = struct {
            pending: *?*ex.ScheduleTask,
            pub const Values = ex.Values(.{bool});
            pub const CompletionBehavior = struct {
                pub const timing = timing_kind;
                pub const affinity = if (timing_kind == .asynchronous) .same_thread else .unknown;
                pub const err = .never;
                pub const stopped = .never;
            };
            pub fn Operation(comptime R: type) type {
                return struct {
                    r: receivers.Receiver(Values, R),
                    pending: *?*ex.ScheduleTask,
                    task: ex.ScheduleTask = .{ .run = run },
                    count: usize = 0,
                    pub fn start(self: *@This()) void {
                        std.safety.assert(self.pending.* == null);
                        self.pending.* = &self.task;
                    }
                    fn run(task: *ex.ScheduleTask) void {
                        const self: *@This() = @fieldParentPtr("task", task);
                        self.count += 1;
                        self.r.setValue(Values{self.count == 1000});
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
                out.* = .{ .r = .init(r), .pending = self.pending };
            }
        };
        var pending: ?*ex.ScheduleTask = null;
        var work = fluent.asSender(Round{ .pending = &pending }).repeatUntil();
        var r: LoopResult = .{};
        var op: connections.Connection(@TypeOf(work), *LoopResult) = undefined;
        try t.expect(@TypeOf(op.child.task) == void);
        try t.expect(@TypeOf(op.child.phase) == void);
        try t.expectEqual(.asynchronous, behavior.timing(@TypeOf(work), environment.UnstoppableEnv));
        try t.expectEqual(.unknown, behavior.timing(@TypeOf(work), environment.Env));
        try t.expectEqual(Round.CompletionBehavior.affinity, behavior.affinity(@TypeOf(work), environment.UnstoppableEnv));
        connections.connectInto(&op, &work, &r);
        defer lifetime.cleanupOperation(&op);
        const before = ex.TrampolineScheduler.submissions();
        op.start();
        for (0..1000) |_| {
            try t.expect(!r.done);
            const task = pending.?;
            pending = null;
            task.run(task);
        }
        try t.expect(r.done and r.err == null and pending == null);
        try t.expectEqual(before, ex.TrampolineScheduler.submissions());
    }
}

test "an early worker hands repeat back to start before reset" {
    const Early = struct {
        active: *bool,
        pub const Values = ex.Values(.{bool});
        pub const CompletionBehavior = struct {
            pub const timing = .asynchronous;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                r: receivers.Receiver(Values, R),
                active: *bool,
                rounds: usize = 0,
                pub fn start(self: *@This()) void {
                    const active = self.active;
                    active.* = true;
                    const thread = std.Thread.spawn(.{}, complete, .{self}) catch @panic("spawn failed");
                    thread.join();
                    active.* = false;
                }
                fn complete(self: *@This()) void {
                    self.rounds += 1;
                    self.r.setValue(Values{self.rounds == 8});
                }
                pub fn reset(self: *@This()) void {
                    if (self.active.*) @panic("reset raced start");
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
            out.* = .{ .r = .init(r), .active = self.active };
        }
    };
    var active = false;
    var work = fluent.asSender(Early{ .active = &active }).repeatUntil();
    var r: LoopResult = .{};
    var op: connections.Connection(@TypeOf(work), *LoopResult) = undefined;
    try t.expect(@TypeOf(op.child.task) == void);
    try t.expect(@TypeOf(op.child.phase) != void);
    try t.expectEqual(.unknown, behavior.timing(@TypeOf(work), environment.UnstoppableEnv));
    connections.connectInto(&op, &work, &r);
    defer lifetime.cleanupOperation(&op);
    const before = ex.TrampolineScheduler.submissions();
    op.start();
    try t.expect(!active and r.done and r.err == null);
    try t.expectEqual(before, ex.TrampolineScheduler.submissions());
}

test "synchronous rounds wait for sender cleanup only on the final result" {
    const Resource = struct {
        pending: *?*ex.ScheduleTask,
        pub const Values = ex.Values(.{bool});
        pub const CompletionBehavior = struct {
            pub const timing = .synchronous;
            pub const affinity = .same_thread;
            pub const err = .never;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                pending: *?*ex.ScheduleTask,
                r: receivers.Receiver(Values, R),
                rounds: usize = 0,
                pub fn start(self: *@This()) void {
                    self.rounds += 1;
                    self.r.setValue(Values{self.rounds == 32});
                }
                pub fn deinit(self: *@This()) HookSender(@This()) {
                    return .{ .owner = self };
                }
                pub fn submitHook(self: *@This(), after: *ex.ScheduleTask) void {
                    std.safety.assert(self.rounds == 32 and self.pending.* == null);
                    self.pending.* = after;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
            out.* = .{ .pending = self.pending, .r = .init(r) };
        }
    };
    var pending: ?*ex.ScheduleTask = null;
    var work = fluent.asSender(Resource{ .pending = &pending }).repeatUntil();
    try t.expectEqual(.unknown, behavior.affinity(@TypeOf(work), environment.UnstoppableEnv));
    try t.expect(!behavior.ChannelOf(@TypeOf(work), environment.UnstoppableEnv, .err).reachable);
    var r: LoopResult = .{};
    var op: connections.Connection(@TypeOf(work), *LoopResult) = undefined;
    connections.connectInto(&op, &work, &r);
    op.start();
    try t.expect(!r.done);
    const task = pending.?;
    pending = null;
    task.run(task);
    try t.expect(r.done and r.err == null);
    try t.expect((try lifetime.cleanupOperation(&op).syncWait(.{})) != null);
    try t.expect(pending == null);
}
