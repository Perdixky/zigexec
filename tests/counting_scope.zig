const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const fluent = ex.execution.sender;
const t = std.testing;
const support = @import("support.zig");
const Empty = support.Empty;
const inline_scheduler: ex.InlineScheduler = .{};
const alloc_env: environment.Env = .{ .allocator = t.allocator };

const Capture = struct {
    completions: usize = 0,
    finished: bool = false,
    stopped: bool = false,
    err: ?anyerror = null,
    token: tokens.StopToken = .{},
    done: support.Event = .{},
    scheduler: ex.StartScheduler = ex.StartScheduler.init(&inline_scheduler),
    pub fn getEnv(self: *@This()) environment.Env {
        return .{ .stop_token = self.token, .start_scheduler = self.scheduler };
    }
    pub fn setValue(self: *@This(), result: anyerror!Empty) void {
        _ = result catch |err| {
            defer self.completeOwnership();
            self.err = err;
            self.completions += 1;
            return;
        };
        defer self.completeOwnership();
        self.completions += 1;
    }
    pub fn setStopped(self: *@This()) void {
        defer self.completeOwnership();
        self.stopped = true;
        self.completions += 1;
    }
    fn completeOwnership(self: *@This()) void {
        self.finished = true;
        self.done.set();
    }
};
/// Completes only when the test calls finish(), which happens before or while
/// the spawned operation is still live. The receiver lives inside the
/// operation, so the gate keeps a small erasing bridge to reach it later.
const Gate = struct {
    context: ?*anyopaque = null,
    complete: ?*const fn (*anyopaque) void = null,
    stoppedQuery: ?*const fn (*anyopaque) bool = null,
    output: Empty = .{},
    const Sender = struct {
        gate: *Gate,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            const Bridge = struct {
                fn accept(ctx: *anyopaque) void {
                    const receiver: *receivers.Receiver(Empty, R) = @ptrCast(@alignCast(ctx));
                    receiver.setValue(.{});
                }
                fn stopped(ctx: *anyopaque) bool {
                    const receiver: *receivers.Receiver(Empty, R) = @ptrCast(@alignCast(ctx));
                    return receiver.getEnv().stop_token.stopRequested();
                }
            };
            return struct {
                gate: *Gate,
                receiver: receivers.Receiver(Empty, R),
                pub fn start(self: *@This()) void {
                    self.gate.context = &self.receiver;
                    self.gate.complete = Bridge.accept;
                    self.gate.stoppedQuery = Bridge.stopped;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .gate = self.gate, .receiver = .init(receiver) };
        }
    };
    fn sender(self: *Gate) Sender {
        return .{ .gate = self };
    }
    fn finish(self: *Gate) void {
        const complete = self.complete orelse @panic("gate completed before its operation started");
        complete(self.context.?);
    }
    fn stopRequested(self: *Gate) bool {
        const query = self.stoppedQuery orelse @panic("gate queried before its operation started");
        return query(self.context.?);
    }
};
const NeverError = struct {
    pub fn call(_: @This(), err: anyerror) void {
        std.debug.panic("unexpected error: {s}", .{@errorName(err)});
    }
};
fn awaitStop() @TypeOf(fluent.asSender(support.AwaitStop{}).uponError(NeverError, .{})) {
    return fluent.asSender(support.AwaitStop{}).uponError(NeverError, .{});
}

test "counting scopes unused destruction empty join and repeated joins allocate nothing" {
    inline for (.{ ex.SimpleCountingScope, ex.CountingScope }) |Scope| {
        var unused: Scope = .{};
        unused.deinit();
        var closed: Scope = .{};
        closed.close();
        closed.deinit();
        var scope: Scope = .{};
        defer scope.deinit();
        try t.expect((try scope.join().syncWait(.{})) != null);
        try t.expect((try scope.join().syncWait(.{})) != null);
        try t.expect(!scope.getToken().tryAssociate().isEngaged());
    }
}

test "association ownership transfer and independent association after join starts" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var first = scope.getToken().tryAssociate();
    var moved = first.take();
    try t.expect(!first.isEngaged());
    first.deinit(); // Empty is harmless.
    var capture: Capture = .{};
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    var second = moved.tryAssociate();
    try t.expect(second.isEngaged());
    moved.deinit();
    try t.expect(!capture.finished);
    second.deinit();
    try t.expect(capture.finished);
    try t.expect(!second.tryAssociate().isEngaged());
}

test "join permits further spawn until last association retires" {
    inline for (.{ ex.SimpleCountingScope, ex.CountingScope }) |Scope| {
        var scope: Scope = .{};
        defer scope.deinit();
        var first: Gate = .{};
        var second: Gate = .{};
        try ex.spawn(first.sender(), scope.getToken(), alloc_env);
        var capture: Capture = .{};
        var join_sender = scope.join();
        var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
        connections.connectInto(&join, &join_sender, &capture);
        join.start();
        try ex.spawn(second.sender(), scope.getToken(), alloc_env);
        first.finish();
        try t.expect(!capture.finished);
        second.finish();
        try t.expect(capture.finished);
        try t.expectEqual(1, capture.completions);
        try t.expectError(error.ScopeClosed, ex.spawn(ex.just(.{}), scope.getToken(), alloc_env));
    }
}

test "close rejects new work without canceling existing work" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate: Gate = .{};
    try ex.spawn(gate.sender(), scope.getToken(), alloc_env);
    scope.close();
    try t.expect(!gate.stopRequested());
    try t.expectError(error.ScopeClosed, ex.spawn(ex.just(.{}), scope.getToken(), alloc_env));
    var capture: Capture = .{};
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    gate.finish();
    try t.expect(capture.finished and !capture.stopped);
}

test "requestStop does not close and future associated work receives stop" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    try ex.spawn(awaitStop(), scope.getToken(), alloc_env);
    scope.requestStop();
    var association = scope.getToken().tryAssociate();
    try t.expect(association.isEngaged());
    try ex.spawn(awaitStop(), scope.getToken(), alloc_env); // Stops inline.
    association.deinit();
    try t.expect((try scope.join().syncWait(.{})) != null); // Join reports no child stop.
}

test "stopped child does not cancel peers or close scope" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate: Gate = .{};
    try ex.spawn(gate.sender(), scope.getToken(), alloc_env);
    try ex.spawn(ex.justStopped(Empty), scope.getToken(), alloc_env);
    try t.expect(!gate.stopRequested());
    try ex.spawn(ex.just(.{}), scope.getToken(), alloc_env);
    gate.finish();
    try t.expect((try scope.join().syncWait(.{})) != null);
}

test "join cancellation never cancels scope children or skips waiting" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var gate: Gate = .{};
    try ex.spawn(gate.sender(), scope.getToken(), alloc_env);
    var capture: Capture = .{ .token = stop.token() };
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    _ = stop.requestStop();
    try t.expect(!capture.finished);
    try t.expect(!gate.stopRequested());
    gate.finish();
    // InlineScheduler observes the join receiver's cancellation on scheduling.
    try t.expect(capture.finished and capture.stopped);
}

test "multiple joiners schedule on their own environments" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var association = scope.getToken().tryAssociate();
    var left_loop: ex.RunLoop = .{};
    var right_loop: ex.RunLoop = .{};
    const left_scheduler = left_loop.getScheduler();
    const right_scheduler = right_loop.getScheduler();
    var left: Capture = .{ .scheduler = ex.StartScheduler.init(&left_scheduler) };
    var right: Capture = .{ .scheduler = ex.StartScheduler.init(&right_scheduler) };
    var first_join = scope.join();
    var one: connections.Connection(@TypeOf(first_join), @TypeOf(&left)) = undefined;
    connections.connectInto(&one, &first_join, &left);
    var second_join = scope.join();
    var two: connections.Connection(@TypeOf(second_join), @TypeOf(&right)) = undefined;
    connections.connectInto(&two, &second_join, &right);
    one.start();
    two.start();
    association.deinit();
    try t.expect(!left.finished and !right.finished);
    left_loop.finish();
    left_loop.run();
    try t.expect(left.finished and !right.finished);
    right_loop.finish();
    right_loop.run();
    try t.expect(right.finished);
}

test "empty join completes inline even when its scheduler rejects submissions" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var loop: ex.RunLoop = .{};
    loop.finish();
    const scheduler = loop.getScheduler();
    try t.expect((try scope.join().syncWait(.{ .start_scheduler = ex.StartScheduler.init(&scheduler) })) != null);
}

test "async join reports scheduler failure only after retirement" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var association = scope.getToken().tryAssociate();
    var loop: ex.RunLoop = .{};
    loop.finish();
    const scheduler = loop.getScheduler();
    var capture: Capture = .{ .scheduler = ex.StartScheduler.init(&scheduler) };
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    try t.expect(!capture.finished);
    association.deinit();
    try t.expect(capture.finished);
    try t.expectEqual(error.SchedulerStopped, capture.err.?);
}

test "spawn allocation failures do not start work and release associations" {
    const Never = struct {
        pub fn call(_: @This()) void {
            @panic("failed spawn started work");
        }
    };
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    const sender = ex.just(.{}).then(Never, .{});
    try t.expectError(error.MissingAllocator, ex.spawn(sender, scope.getToken(), .{}));
    try t.expectError(error.OutOfMemory, ex.spawn(sender, scope.getToken(), .{ .allocator = t.failing_allocator }));
    _ = try scope.join().syncWait(.{});
}

test "spawn forwards explicit Env and reclaims synchronous completions" {
    const Check = struct {
        count: *usize,
        pub fn call(self: @This(), allocator: std.mem.Allocator) void {
            std.safety.assert(allocator.ptr == t.allocator.ptr);
            self.count.* += 1;
        }
    };
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var count: usize = 0;
    for (0..1000) |_| try ex.spawn(ex.readAllocator().then(Check, .{&count}).uponError(NeverError, .{}), scope.getToken(), alloc_env);
    _ = try scope.join().syncWait(.{});
    try t.expectEqual(1000, count);
}

test "handled child error stays local and join has no error aggregation" {
    const Handle = struct {
        handled: *bool,
        pub fn call(self: @This(), err: anyerror) void {
            std.safety.assert(err == error.ChildFailed);
            self.handled.* = true;
        }
    };
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate: Gate = .{};
    var handled = false;
    try ex.spawn(gate.sender(), scope.getToken(), alloc_env);
    try ex.spawn(ex.justError(Empty, error.ChildFailed).uponError(Handle, .{&handled}), scope.getToken(), alloc_env);
    try t.expect(handled and !gate.stopRequested());
    gate.finish();
    _ = try scope.join().syncWait(.{});
}

test "token wrap combines receiver and scope cancellation without acquiring association" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit(); // Only wrap: scope remains unused.
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var capture: Capture = .{ .token = stop.token() };
    var sender = scope.getToken().wrap(support.AwaitStop{});
    var op: connections.Connection(@TypeOf(sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&op, &sender, &capture);
    op.start();
    _ = stop.requestStop();
    try t.expect(capture.finished and capture.stopped);
}

test "scope may be destroyed by first joiner while remaining joiners are notified" {
    const Destroy = struct {
        scope: *ex.SimpleCountingScope,
        done: bool = false,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .start_scheduler = ex.StartScheduler.init(&inline_scheduler) };
        }
        pub fn setValue(self: *@This(), result: anyerror!Empty) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("error");
            };
            defer self.completeOwnership();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("stopped");
        }
        fn completeOwnership(self: *@This()) void {
            self.scope.deinit();
            t.allocator.destroy(self.scope);
            self.done = true;
        }
    };
    const scope = try t.allocator.create(ex.SimpleCountingScope);
    scope.* = .{};
    var association = scope.getToken().tryAssociate();
    var last: Capture = .{};
    var first: Destroy = .{ .scope = scope };
    var first_join = scope.join();
    var one: connections.Connection(@TypeOf(first_join), @TypeOf(&last)) = undefined;
    connections.connectInto(&one, &first_join, &last);
    var second_join = scope.join();
    var two: connections.Connection(@TypeOf(second_join), @TypeOf(&first)) = undefined;
    connections.connectInto(&two, &second_join, &first);
    one.start();
    two.start();
    association.deinit();
    try t.expect(first.done and last.finished);
}

test "counting scope survives synchronous cancellation dispatch until join retirement" {
    const Destroy = struct {
        scope: *ex.CountingScope,
        done: bool = false,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .start_scheduler = ex.StartScheduler.init(&inline_scheduler) };
        }
        pub fn setValue(self: *@This(), result: anyerror!Empty) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("error");
            };
            defer self.completeOwnership();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("join must succeed");
        }
        fn completeOwnership(self: *@This()) void {
            self.scope.deinit();
            t.allocator.destroy(self.scope);
            self.done = true;
        }
    };
    const scope = try t.allocator.create(ex.CountingScope);
    scope.* = .{};
    for (0..32) |_| try ex.spawn(awaitStop(), scope.getToken(), alloc_env);
    var capture: Destroy = .{ .scope = scope };
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    scope.requestStop();
    try t.expect(capture.done);
}

test "concurrent spawn and completions while join is active" {
    const Child = struct {
        count: *std.atomic.Value(usize),
        pub fn call(self: @This()) void {
            _ = self.count.fetchAdd(1, .monotonic);
        }
    };
    const Producer = struct {
        fn run(token: ex.SimpleCountingScope.Token, scheduler: ex.ThreadPool.Scheduler, count: *std.atomic.Value(usize)) void {
            for (0..100) |_| ex.spawn(ex.schedule(scheduler).then(Child, .{count}).uponError(NeverError, .{}), token, alloc_env) catch @panic("spawn failed");
        }
    };
    const pool = try ex.ThreadPool.init(t.allocator, 4);
    defer pool.deinit();
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var producers_alive = scope.getToken().tryAssociate();
    var count: std.atomic.Value(usize) = .init(0);
    var capture: Capture = .{};
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    var producers: [4]std.Thread = undefined;
    for (&producers) |*thread| thread.* = try std.Thread.spawn(.{}, Producer.run, .{ scope.getToken(), pool.getScheduler(), &count });
    for (producers) |thread| thread.join();
    producers_alive.deinit();
    _ = try scope.join().syncWait(.{});
    capture.done.wait();
    try t.expect(capture.finished);
    try t.expectEqual(400, count.load(.acquire));
}

test "spawn infers no-error property through factories and recovery" {
    const Factory = struct {
        pub fn call(_: @This()) ex.Just(.{}) {
            return ex.just(.{});
        }
    };
    const Recover = struct {
        pub fn call(_: @This(), _: anyerror) ex.Just(.{}) {
            return ex.just(.{});
        }
    };
    const EmptyErrors = struct {
        pub fn call(_: @This()) error{}!void {}
    };
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    const chain = ex.just(.{}).letValue(Factory, .{}).then(EmptyErrors, .{});
    try ex.spawn(chain, scope.getToken(), alloc_env);
    try ex.spawn(ex.justError(Empty, error.Handled).letError(Recover, .{}), scope.getToken(), alloc_env);
    try ex.spawn(ex.whenAll(.{ ex.just(.{}), ex.just(.{}).startsOn(inline_scheduler) }), scope.getToken(), alloc_env);
    _ = try scope.join().syncWait(.{});
}

test "invalid join environment still waits for child retirement before reporting" {
    const Receiver = struct {
        err: ?anyerror = null,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!Empty) void {
            _ = result catch |err| {
                self.err = err;
                return;
            };
            @panic("missing scheduler");
        }
        pub fn setStopped(_: *@This()) void {
            @panic("stopped");
        }
    };
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var gate: Gate = .{};
    try ex.spawn(gate.sender(), scope.getToken(), alloc_env);
    var receiver: Receiver = .{};
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&receiver)) = undefined;
    connections.connectInto(&join, &join_sender, &receiver);
    join.start();
    try t.expectEqual(null, receiver.err);
    gate.finish();
    try t.expectEqual(error.MissingStartScheduler, receiver.err.?);
}

test "syncWait asynchronous join resumes on waiting thread by default" {
    const Work = struct {
        entered: *support.Event,
        pub fn call(self: @This()) void {
            self.entered.wait();
        }
    };
    const BeginJoin = struct {
        const Self = @This();
        entered: *support.Event,
        scope: *ex.SimpleCountingScope,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: receivers.Receiver(Empty, R),
                join_op: ex.SimpleCountingScope.Join.Operation(receivers.Receiver(Empty, R)) = undefined,
                pub fn start(self: *@This()) void {
                    var join = self.sender.scope.join();
                    join.connectInto(&self.join_op, self.receiver);
                    self.join_op.start(); // Registered while worker is still blocked.
                    self.sender.entered.set();
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
    const CheckThread = struct {
        expected: std.Thread.Id,
        pub fn call(self: @This()) !void {
            try t.expectEqual(self.expected, std.Thread.getCurrentId());
        }
    };
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    var entered: support.Event = .{};
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    try ex.spawn(ex.schedule(pool.getScheduler()).then(Work, .{&entered}).uponError(NeverError, .{}), scope.getToken(), alloc_env);
    _ = try fluent.asSender(BeginJoin{ .entered = &entered, .scope = &scope }).then(CheckThread, .{std.Thread.getCurrentId()}).syncWait(.{});
}

test "spawn deallocates operation before releasing the scope association" {
    const Check = struct {
        allocator: *t.FailingAllocator,
        pub fn call(self: @This()) void {
            std.safety.assert(self.allocator.allocations == 1);
            std.safety.assert(self.allocator.deallocations == 1);
            std.safety.assert(self.allocator.allocated_bytes == self.allocator.freed_bytes);
        }
    };
    var allocator = t.FailingAllocator.init(t.allocator, .{});
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var gate: Gate = .{};
    try ex.spawn(gate.sender(), scope.getToken(), .{ .allocator = allocator.allocator() });
    var capture: Capture = .{};
    var join_sender = scope.join().then(Check, .{&allocator});
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    try t.expectEqual(0, allocator.deallocations);
    gate.finish();
    try t.expect(capture.finished);
}

test "associate and syncWait keep scope join pending until deferred child cleanup finishes" {
    const DeferredCleanup = struct {
        const DeferredGate = struct {
            pending: ?*ex.ScheduleTask = null,
            fn finish(self: *@This()) void {
                const after = self.pending.?;
                self.pending = null;
                after.run(after);
            }
        };
        gate: *DeferredGate,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                gate: *DeferredGate,
                receiver: receivers.Receiver(Empty, R),
                pub fn start(self: *@This()) void {
                    self.receiver.setValue(.{});
                }
                pub fn deinit(self: *@This()) support.HookSender(@This()) {
                    return .{ .owner = self };
                }
                pub fn submitHook(self: *@This(), task: *ex.ScheduleTask) void {
                    self.gate.pending = task;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .gate = self.gate, .receiver = .init(receiver) };
        }
    };

    // 1. Associated.deinit with deferred child cleanup must hold association until the cleanup receiver fires.
    {
        var scope: ex.SimpleCountingScope = .{};
        defer scope.deinit();
        var gate: DeferredCleanup.DeferredGate = .{};
        const DirectReceiver = struct {
            pub fn getEnv(_: @This()) environment.Env {
                return .{};
            }
            pub fn setValue(_: @This(), _: anyerror!Empty) void {}
            pub fn setStopped(_: @This()) void {}
        };
        var s2 = fluent.asSender(DeferredCleanup{ .gate = &gate }).associate(scope.getToken());
        var join_capture: Capture = .{};
        var join_op_sender = scope.join();
        var join_op: connections.Connection(@TypeOf(join_op_sender), @TypeOf(&join_capture)) = undefined;
        connections.connectInto(&join_op, &join_op_sender, &join_capture);
        join_op.start();

        var raw_op: ex.protocol.operation.OperationOf(@TypeOf(s2), DirectReceiver) = undefined;
        s2.connectInto(&raw_op, DirectReceiver{});
        raw_op.start();
        try t.expect(!join_capture.finished);

        const After = struct {
            ran: *bool,
            pub fn getEnv(_: @This()) environment.Env {
                return .{};
            }
            pub fn setStopped(_: @This()) void {
                unreachable;
            }
            pub fn setValue(self: @This(), result: error{}!Empty) void {
                _ = result catch unreachable;
                self.ran.* = true;
            }
        };
        var cleanup_ran = false;
        var cleanup = ex.execution.cleanup.cleanupOperation(&raw_op);
        var release: connections.Connection(@TypeOf(cleanup), After) = undefined;
        connections.connectInto(&release, &cleanup, After{ .ran = &cleanup_ran });
        release.start();
        // Deferred cleanup has NOT finished yet: join must remain pending!
        try t.expect(!cleanup_ran);
        try t.expect(!join_capture.finished);
        gate.finish();
        try t.expect(cleanup_ran);
        try t.expect(join_capture.finished);
    }

    // 2. syncWait runs deferred child cleanup BEFORE releasing CountingScope associations.
    {
        const CleanupTracker = struct {
            cleaned: *std.atomic.Value(bool),
            pub const Values = Empty;
            pub fn Operation(comptime R: type) type {
                return struct {
                    cleaned: *std.atomic.Value(bool),
                    receiver: receivers.Receiver(Empty, R),
                    pub fn start(self: *@This()) void {
                        self.receiver.setValue(.{});
                    }
                    const Cleanup = environment.StartSchedulerOf(ex.protocol.receiver.EnvOf(R)).Schedule.Then(finish, .{*std.atomic.Value(bool)}).UponError(NeverError, .{});
                    pub fn deinit(self: *@This()) Cleanup {
                        const scheduler = self.receiver.getEnv().getStartScheduler() catch unreachable;
                        return scheduler.schedule().then(finish, .{self.cleaned}).uponError(NeverError, .{});
                    }
                    fn finish(cleaned: *std.atomic.Value(bool)) void {
                        cleaned.store(true, .release);
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .cleaned = self.cleaned, .receiver = .init(receiver) };
            }
        };
        const CheckCleaned = struct {
            cleaned: *std.atomic.Value(bool),
            saw_cleaned: *bool,
            pub fn call(self: @This()) void {
                self.saw_cleaned.* = self.cleaned.load(.acquire);
            }
        };
        const JoinDone = struct {
            done: support.Event = .{},
            pub fn getEnv(_: *@This()) environment.Env {
                return .{ .start_scheduler = ex.StartScheduler.init(&inline_scheduler) };
            }
            pub fn setValue(self: *@This(), result: anyerror!Empty) void {
                _ = result catch |err| {
                    std.debug.panic("unexpected join error {s}", .{@errorName(err)});
                    return;
                };
                self.done.set();
            }
            pub fn setStopped(_: *@This()) void {
                @panic("unexpected join stop");
            }
        };
        const pool = try ex.ThreadPool.init(t.allocator, 1);
        defer pool.deinit();
        var scope: ex.SimpleCountingScope = .{};
        defer scope.deinit();
        var cleaned = std.atomic.Value(bool).init(false);
        var saw_cleaned = false;
        const associated = fluent.asSender(CleanupTracker{ .cleaned = &cleaned }).startsOn(pool.getScheduler()).associate(scope.getToken());
        var join_done: JoinDone = .{};
        var join_sender = scope.join().then(CheckCleaned, .{ &cleaned, &saw_cleaned });
        var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&join_done)) = undefined;
        connections.connectInto(&join, &join_sender, &join_done);
        join.start();
        _ = try associated.syncWait(.{});
        join_done.done.wait();
        try t.expect(saw_cleaned);
    }

    // 3. spawn keeps an associated child's scope association until deferred child cleanup finishes.
    {
        var outer_scope: ex.SimpleCountingScope = .{};
        defer outer_scope.deinit();
        var inner_scope: ex.SimpleCountingScope = .{};
        defer inner_scope.deinit();
        var gate: DeferredCleanup.DeferredGate = .{};
        var associated = fluent.asSender(DeferredCleanup{ .gate = &gate }).associate(inner_scope.getToken());
        errdefer associated.deinit();
        var inner_join_capture: Capture = .{};
        var inner_join_sender = inner_scope.join();
        var inner_join: connections.Connection(@TypeOf(inner_join_sender), @TypeOf(&inner_join_capture)) = undefined;
        connections.connectInto(&inner_join, &inner_join_sender, &inner_join_capture);
        inner_join.start();
        try ex.spawn(associated, outer_scope.getToken(), alloc_env);
        // The child completed, but its cleanup sender is waiting on the gate.
        try t.expect(!inner_join_capture.finished);
        gate.finish();
        try t.expect(inner_join_capture.finished);
        _ = try outer_scope.join().syncWait(.{});
    }
}

test "Semaphore.acquire and Channel.receive are directly spawnable, trampoline deep chains, and allow nested syncWait" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var sem = try ex.sync.Semaphore.init(0, 1);
    var ch = try ex.sync.Channel(u32).init(t.allocator, 1);
    defer ch.deinit();
    const Discard = struct {
        pub fn call(_: @This(), _: ?u32) void {}
    };
    try ex.spawn(sem.acquire(), scope.getToken(), alloc_env);
    try ex.spawn(ch.receive().then(Discard, .{}), scope.getToken(), alloc_env);
    try sem.release();
    ch.close();
    _ = try scope.join().syncWait(.{});

    // Deep synchronous re-entrant release chain exercises Batch.run() trampoline,
    // including a nested syncWait on another semaphore inside the callback.
    var chain_sem = try ex.sync.Semaphore.init(1, 1);
    var nested_sem = try ex.sync.Semaphore.init(1, 1);
    const Step = struct {
        sem: *ex.sync.Semaphore,
        nested: *ex.sync.Semaphore,
        remaining: *usize,
        pub fn call(self: @This()) !bool {
            if (self.remaining.* % 500 == 0) {
                _ = try self.nested.acquire().syncWait(.{});
                try self.nested.release();
            }
            self.remaining.* -= 1;
            try self.sem.release();
            return self.remaining.* == 0;
        }
    };
    var remaining: usize = 2000;
    _ = try chain_sem.acquire().then(Step, .{ &chain_sem, &nested_sem, &remaining }).repeatUntil().syncWait(.{});
    try t.expectEqual(@as(usize, 0), remaining);
}

test "infallible stored completions can be spawned without error declarations" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    const plain = ex.just(.{});
    const done = ex.just(true).repeatUntil();
    const joined = ex.whenAll(.{ done, ex.whenAny(.{ plain, plain }) });
    const steps = ex.sequence(.{ joined, plain.continuesOn(inline_scheduler) });
    try ex.spawn(steps.retire(), scope.getToken(), alloc_env);
    _ = try scope.join().syncWait(.{});
}
