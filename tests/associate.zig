const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;
const Empty = ex.Values(.{});
const inline_scheduler: ex.InlineScheduler = .{};
const Capture = struct {
    finished: bool = false,
    pub fn getEnv(_: *@This()) ex.Env {
        return .{ .start_scheduler = ex.StartScheduler.init(&inline_scheduler) };
    }
    pub fn setValue(self: *@This(), _: *const Empty) void {
        defer self.completeOwnership();
    }
    pub fn setError(self: *@This(), _: anyerror) void {
        defer self.completeOwnership();
        @panic("unexpected error");
    }
    pub fn setStopped(self: *@This()) void {
        defer self.completeOwnership();
        @panic("unexpected stop");
    }
    fn completeOwnership(self: *@This()) void {
        self.finished = true;
    }
};

fn addOne(value: i64) i64 {
    return value + 1;
}

fn makeAssociatedTask(scope: *ex.CountingScope) ex.Associated(ex.Just(.{i64}), ex.CountingScope.Token).Then(addOne, .{}) {
    var assoc = ex.associate(ex.just(@as(i64, 41)), scope.getToken());
    defer assoc.deinit();
    return assoc.move().then(addOne, .{});
}

test "associate is eager association, lazy execution, and directly composable by value" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var count: usize = 0;
    const Work = struct {
        count: *usize,
        pub fn call(self: @This()) i64 {
            self.count.* += 1;
            return 42;
        }
    };
    var first = ex.associate(ex.just(.{}).then(Work, .{&count}), scope.getToken());
    errdefer first.deinit();
    try t.expect(first.isEngaged());
    try t.expectEqual(0, count);

    var second = first.clone();
    errdefer second.deinit();
    var unused = first.clone();
    unused.deinit();

    var capture: Capture = .{};
    var join: ex.Connection(@TypeOf(scope.join()), @TypeOf(&capture)) = undefined;
    ex.connectInto(&join, scope.join(), &capture);
    join.start();
    try t.expect(!capture.finished);

    try t.expectEqual(42, (try first.syncWait(.{})).?[0]);
    try t.expect(!capture.finished); // `second` still holds an association.
    try t.expectEqual(42, (try second.syncWait(.{})).?[0]);
    try t.expectEqual(2, count);
    try t.expect(capture.finished);
}

test "associate can be composed and returned by value from helper functions" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    const task = makeAssociatedTask(&scope);
    try t.expectEqual(42, (try task.syncWait(.{})).?[0]);
    _ = try scope.join().syncWait(.{});
}

test "associate refusal skips connecting child and stops; pre-close association survives close" {
    const ConnectProbe = struct {
        connected: *usize,
        started: *usize,
        pub const Values = ex.Values(.{i64});
        pub const can_error = false;
        pub fn Operation(comptime R: type) type {
            return struct {
                started: *usize,
                receiver: ex.TypedReceiver(Values, R),
                output: Values = .{42},
                pub fn start(self: *@This()) void {
                    self.started.* += 1;
                    self.receiver.setValue(&self.output);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            self.connected.* += 1;
            out.* = .{ .started = self.started, .receiver = .init(receiver) };
        }
    };

    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var connected: usize = 0;
    var started: usize = 0;

    var pre_close = ex.associate(ex.asSender(ConnectProbe{ .connected = &connected, .started = &started }), scope.getToken());
    errdefer pre_close.deinit();
    scope.close();

    var rejected = pre_close.clone();
    defer rejected.deinit();
    try t.expect(!rejected.isEngaged());
    try t.expectEqual(null, try rejected.syncWait(.{}));
    // P3149: disengaged associate must not connect or start the child sender.
    try t.expectEqual(0, connected);
    try t.expectEqual(0, started);

    var direct_rejected = ex.associate(ex.asSender(ConnectProbe{ .connected = &connected, .started = &started }), scope.getToken());
    try t.expect(!direct_rejected.isEngaged());
    try t.expectEqual(null, try direct_rejected.syncWait(.{}));
    try t.expectEqual(0, connected);

    // Pre-close association still connects and runs after close().
    try t.expectEqual(42, (try pre_close.syncWait(.{})).?[0]);
    try t.expectEqual(1, connected);
    try t.expectEqual(1, started);
    _ = try scope.join().syncWait(.{});
}

test "associated operation retains association across downstream scheduling until cleanup" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    const associated = ex.associate(ex.just(.{}), scope.getToken());
    var loop: ex.RunLoop = .{};
    const task = associated.continuesOn(loop.getScheduler());
    const CleanupRoot = struct {
        finished: bool = false,
        cleaned: bool = false,
        pub fn getEnv(_: *@This()) ex.Env {
            return .{ .start_scheduler = ex.StartScheduler.init(&inline_scheduler) };
        }
        pub fn setValue(self: *@This(), _: *const Empty) void {
            self.finished = true;
        }
        pub fn setError(_: *@This(), _: anyerror) void {
            @panic("unexpected error");
        }
        pub fn setStopped(_: *@This()) void {
            @panic("unexpected stop");
        }
    };
    var work_capture: CleanupRoot = .{};
    var work: ex.Connection(@TypeOf(task), @TypeOf(&work_capture)) = undefined;
    ex.connectInto(&work, task, &work_capture);
    work.start();
    var joined: Capture = .{};
    var join: ex.Connection(@TypeOf(scope.join()), @TypeOf(&joined)) = undefined;
    ex.connectInto(&join, scope.join(), &joined);
    join.start();
    try t.expect(!joined.finished);
    loop.finish();
    loop.run();
    try t.expect(work_capture.finished);
    try t.expect(!joined.finished); // Association held until cleanup runs.
    const After = struct {
        cleaned: *bool,
        pub fn run(self: @This()) void {
            self.cleaned.* = true;
        }
    };
    ex.cleanupOperation(&work, After{ .cleaned = &work_capture.cleaned });
    try t.expect(work_capture.cleaned and joined.finished);
}

test "associated sender preserves can_error=false and supports cancellation and errors" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    const Infallible = ex.Associated(ex.Just(.{}), ex.CountingScope.Token);
    try t.expect(!Infallible.can_error);
    try t.expect(Infallible.one_shot);

    // Direct spawn without needing a bogus uponError wrapper.
    try ex.spawn(ex.associate(ex.just(.{}), scope.getToken()), scope.getToken(), .{ .allocator = t.allocator });

    const failed = ex.associate(ex.justError(Empty, error.Failed), scope.getToken());
    try t.expectError(error.Failed, failed.syncWait(.{}));

    scope.requestStop();
    const stopped = ex.associate(ex.schedule(inline_scheduler), scope.getToken());
    try t.expectEqual(null, try stopped.syncWait(.{}));
    _ = try scope.join().syncWait(.{});
}

test "multiple associated branches compose with whenAll and whenAny" {
    var a: ex.SimpleCountingScope = .{};
    defer a.deinit();
    var b: ex.SimpleCountingScope = .{};
    defer b.deinit();
    const task = ex.whenAll(.{
        ex.associate(ex.just(@as(i64, 10)), a.getToken()),
        ex.associate(ex.just(@as(i64, 20)), b.getToken()),
    });
    const result = (try task.syncWait(.{})).?;
    try t.expectEqual(10, result[0]);
    try t.expectEqual(20, result[1]);
    _ = try a.join().syncWait(.{});
    _ = try b.join().syncWait(.{});

    var c_scope: ex.SimpleCountingScope = .{};
    defer c_scope.deinit();
    const any_task = ex.whenAny(.{ .winner = ex.associate(ex.just(@as(i64, 7)), c_scope.getToken()) });
    try t.expectEqual(7, (try any_task.syncWait(.{})).?[0]);
    _ = try c_scope.join().syncWait(.{});
}

test "repeat factory can associate fresh senders each round" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var rounds: usize = 0;
    const Tick = struct {
        rounds: *usize,
        pub fn call(self: @This()) bool {
            self.rounds.* += 1;
            return self.rounds.* == 100;
        }
    };
    const MakeRound = struct {
        token: ex.SimpleCountingScope.Token,
        rounds: *usize,
        pub fn call(self: @This()) ex.Associated(ex.Just(.{}).Then(Tick, .{}), ex.SimpleCountingScope.Token) {
            return ex.associate(ex.just(.{}).then(Tick, .{self.rounds}), self.token);
        }
    };
    _ = try ex.just(.{}).letValue(MakeRound, .{ scope.getToken(), &rounds }).repeatUntil().syncWait(.{});
    _ = try scope.join().syncWait(.{});
    try t.expectEqual(100, rounds);
}

test "custom minimal P3815 scope_token and scope_association work with associate and spawn" {
    const CustomScope = struct {
        active: std.atomic.Value(usize) = .init(0),
        closed: std.atomic.Value(bool) = .init(false),
        const Scope = @This();

        const Assoc = struct {
            scope: ?*Scope = null,
            pub fn isEngaged(self: @This()) bool {
                return self.scope != null;
            }
            pub fn tryAssociate(self: @This()) @This() {
                const s = self.scope orelse return .{};
                return s.tryAssociate();
            }
            pub fn take(self: *@This()) @This() {
                const moved = self.*;
                self.* = .{};
                return moved;
            }
            pub fn deinit(self: *@This()) void {
                const s = self.scope orelse return;
                self.scope = null;
                _ = s.active.fetchSub(1, .acq_rel);
            }
        };

        const Token = struct {
            scope: *Scope,
            pub fn tryAssociate(self: @This()) Assoc {
                return self.scope.tryAssociate();
            }
            pub fn wrap(_: @This(), sender: anytype) @TypeOf(sender) {
                return sender;
            }
        };

        fn tryAssociate(self: *Scope) Assoc {
            if (self.closed.load(.acquire)) return .{};
            _ = self.active.fetchAdd(1, .acq_rel);
            return .{ .scope = self };
        }
        fn getToken(self: *Scope) Token {
            return .{ .scope = self };
        }
    };

    try t.expect(ex.meta.isScopeAssociation(CustomScope.Assoc));
    try t.expect(ex.meta.isScopeToken(CustomScope.Token));

    var custom: CustomScope = .{};
    const task = ex.associate(ex.just(@as(i64, 99)), custom.getToken());
    try t.expectEqual(1, custom.active.load(.acquire));
    try t.expectEqual(99, (try task.syncWait(.{})).?[0]);
    try t.expectEqual(0, custom.active.load(.acquire));

    try ex.spawn(ex.just(.{}), custom.getToken(), .{ .allocator = t.allocator });
    try t.expectEqual(0, custom.active.load(.acquire));
}
