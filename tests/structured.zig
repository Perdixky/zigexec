const std = @import("std");
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const fluent = ex.execution.sender;
const t = std.testing;
const support = @import("support.zig");
const Token = ex.AsyncScopeToken;
const Empty = ex.Values(.{});
const env = .{ .allocator = t.allocator };

test "letAsyncScope inherits allocation, waits for nested spawn and returns the body value" {
    const Job = struct {
        fn increment(n: *usize) void {
            n.* += 1;
        }
        fn nested(n: *usize, token: Token) !void {
            try token.spawn(ex.just(.{}).then(increment, .{n}));
        }
        fn run(n: *usize, loop: *ex.RunLoop, token: Token, x: i64) !ex.Just(.{i64}) {
            try token.spawn(loop.getScheduler().schedule().then(nested, .{ n, token }));
            loop.finish();
            return ex.just(x + 1);
        }
    };
    var loop: ex.RunLoop = .{};
    var count: usize = 0;
    const thread = try std.Thread.spawn(.{}, ex.RunLoop.run, .{&loop});
    defer thread.join();
    const work = ex.just(41).letAsyncScope(Job.run, .{ &count, &loop });
    try t.expectEqual(42, (try work.syncWait(env)).?[0]);
    try t.expectEqual(1, count);
}

test "letAsyncScope captures spawn errors, cancels siblings and joins on factory failure" {
    const Job = struct {
        fn wait(token: Token) !void {
            try token.spawn(fluent.asSender(support.AwaitStop{}));
        }
        fn failed(token: Token) !void {
            try wait(token);
            try ex.spawn(ex.justError(Empty, error.ChildFailed), token, env);
        }
        fn factory(token: Token) !void {
            try wait(token);
            return error.FactoryFailed;
        }
        fn body(token: Token) !ex.JustError(.{}) {
            try wait(token);
            return ex.justError(Empty, error.BodyFailed);
        }
        fn stop(token: Token) !ex.JustStopped(.{}) {
            try wait(token);
            return ex.justStopped(Empty);
        }
    };
    try t.expectError(error.ChildFailed, ex.letAsyncScope(ex.just(.{}), Job.failed, .{}).syncWait(env));
    try t.expectError(error.FactoryFailed, ex.just(.{}).letAsyncScope(Job.factory, .{}).syncWait(env));
    try t.expectError(error.BodyFailed, ex.just(.{}).letAsyncScope(Job.body, .{}).syncWait(env));
    try t.expectEqual(null, try ex.just(.{}).letAsyncScope(Job.stop, .{}).syncWait(env));
    try t.expectError(error.OutOfMemory, ex.just(.{}).letAsyncScope(Job.wait, .{}).syncWait(.{ .allocator = t.failing_allocator }));
    try t.expectError(error.Upstream, ex.justError(Empty, error.Upstream).letAsyncScope(Job.wait, .{}).syncWait(.{}));
}

test "letAsyncScope retires a returned association and consumes its future before join" {
    const Job = struct {
        fn assoc(token: Token) ex.Associated(ex.Just(.{i64}), Token) {
            return ex.just(21).associate(token);
        }
        fn result(token: Token, n: i64) !ex.SpawnFuture(ex.Just(.{i64}), Token) {
            return token.spawnFuture(ex.just(2 * n));
        }
    };
    const first = ex.just(.{}).letAsyncScope(Job.assoc, .{});
    try t.expectEqual(42, (try first.letAsyncScope(Job.result, .{}).syncWait(env)).?[0]);
    try t.expectEqual(21, (try first.syncWait(.{ .allocator = t.failing_allocator })).?[0]);
}

test "async scope forwards a prior parent stop" {
    const Job = struct {
        fn run(token: Token) !void {
            try token.spawn(fluent.asSender(support.AwaitStop{}));
        }
    };
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    _ = try ex.just(.{}).letAsyncScope(Job.run, .{}).syncWait(.{ .stop_token = stop.token(), .allocator = t.allocator });
}

test "parent cancellation reaches active children while joining and while the body is running" {
    const Job = struct {
        fn joined(token: Token) !void {
            try token.spawn(fluent.asSender(support.AwaitStop{}));
        }
        fn running(token: Token) !fluent.Sender(support.AwaitStop) {
            try joined(token);
            return fluent.asSender(support.AwaitStop{});
        }
    };
    const Capture = struct {
        token: tokens.StopToken,
        completed: usize = 0,
        stopped: bool = false,
        pub fn getEnv(self: *const @This()) environment.Env {
            return .{ .allocator = t.allocator, .stop_token = self.token, .start_scheduler = .init(ex.InlineScheduler{}) };
        }
        pub fn setValue(self: *@This(), result: anyerror!Empty) void {
            _ = result catch unreachable;
            self.completed += 1;
        }
        pub fn setStopped(self: *@This()) void {
            self.completed += 1;
            self.stopped = true;
        }
    };
    inline for (.{ false, true }) |running| {
        var stop: tokens.StopSource = .{};
        defer stop.deinit();
        var receiver: Capture = .{ .token = stop.token() };
        var work = ex.just(.{}).letAsyncScope(if (running) Job.running else Job.joined, .{});
        var op: connections.Connection(@TypeOf(work), *Capture) = undefined;
        connections.connectInto(&op, &work, &receiver);
        op.start();
        try t.expectEqual(0, receiver.completed);
        _ = stop.requestStop();
        try t.expectEqual(1, receiver.completed);
        try t.expectEqual(running, receiver.stopped);
    }
}

test "LWG 4504 join finishes when the last association was released before start" {
    inline for (.{ ex.SimpleCountingScope, ex.CountingScope }) |Scope| {
        for ([_]bool{ false, true }) |close| {
            var scope: Scope = .{};
            defer scope.deinit();
            var assoc = scope.getToken().tryAssociate();
            try t.expect(assoc.isEngaged());
            assoc.deinit();
            if (close) scope.close();
            try t.expect((try scope.join().syncWait(.{})) != null);
            try t.expect(!scope.getToken().tryAssociate().isEngaged());
        }
    }
}

test "environment overlay and unstoppable change only child queries" {
    const Check = struct {
        fn shielded(child_env: environment.Env) !void {
            try t.expect(!child_env.stop_token.stopPossible());
            try t.expectEqual(t.failing_allocator.ptr, (try child_env.getSchedulerAllocator()).ptr);
        }
        fn sibling(child_env: environment.Env) !void {
            try t.expect(child_env.stop_token.stopRequested());
            try t.expectEqual(t.allocator.ptr, (try child_env.getSchedulerAllocator()).ptr);
        }
    };
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const outer: environment.Env = .{ .stop_token = stop.token(), .allocator = t.allocator };
    const read = ex.readEnv().writeEnv(.{ .scheduler_allocator = t.failing_allocator }).unstoppable();
    // The sibling's token borrows whenAll's stop source until the branch completes.
    const checks = ex.whenAll(.{
        read.then(Check.shielded, .{}),
        ex.readEnv().then(Check.sibling, .{}),
    });
    try t.expect((try checks.syncWait(outer)) != null);
    const sub = ex.just(1).writeEnv(.{ .stop_token = tokens.NeverStopToken{} }).unstoppable();
    try t.expectEqual(1, (try sub.syncWait(outer)).?[0]);
}

test "on restores the caller thread, affine shields only the return schedule" {
    const Here = struct {
        fn id() std.Thread.Id {
            return std.Thread.getCurrentId();
        }
        fn check(worker: std.Thread.Id) !void {
            try t.expect(worker != id());
        }
    };
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const caller = Here.id();
    const work = ex.just(.{}).then(Here.id, .{}).on(pool.getScheduler()).then(Here.check, .{}).then(Here.id, .{});
    try t.expectEqual(caller, (try work.syncWait(.{})).?[0]);
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expectEqual(42, (try ex.just(42).affine().syncWait(.{ .stop_token = stop.token() })).?[0]);
    try t.expectEqual(42, (try ex.scheduleFrom(ex.InlineScheduler{}, ex.just(42)).syncWait(.{})).?[0]);
}

test "stopped adapters distinguish empty optional from cancellation and preserve errors" {
    const stopped = ex.justStopped(ex.Values(.{i64}));
    try t.expectEqual(null, (try stopped.stoppedAsOptional().syncWait(.{})).?[0]);
    try t.expectEqual(42, (try ex.just(42).stoppedAsOptional().syncWait(.{})).?[0].?);
    try t.expectError(error.Aborted, stopped.stoppedAsError(error.Aborted).syncWait(.{}));
    try t.expectError(error.Original, ex.justError(Empty, error.Original).stoppedAsError(error.Aborted).syncWait(.{}));
}

test "variant adaptors group complete success tuples and preserve other channels" {
    const work = ex.just(.{ 1, true });
    const pair = (try ex.whenAllWithVariant(.{ work, ex.just(.{}) }).syncWait(.{})).?;
    try t.expectEqual(1, pair[0].value[0]);
    try t.expectEqual(0, pair[1].value.len);
    try t.expect((try work.syncWaitWithVariant(.{})).?.value[1]);
    try t.expectEqual(null, try ex.justStopped(Empty).syncWaitWithVariant(.{}));
}

test "bulk policies cover every index once with no per-index allocation" {
    const Ops = struct {
        fn chunk(begin: usize, end: usize, out: *[23]usize) void {
            for (begin..end) |i| out[i] += i + 1;
        }
        fn index(i: usize, out: *[23]usize) !void {
            out[i] *= 2;
        }
        fn fail(i: usize) !void {
            if (i == 4) return error.BadIndex;
        }
    };
    var output: [23]usize = @splat(0);
    const pool = try ex.ThreadPool.init(t.allocator, 3);
    defer pool.deinit();
    const policy = ex.parallel(pool.getScheduler(), 4);
    const work = ex.just(&output).bulkChunked(policy, 23, Ops.chunk, .{}).bulkUnchunked(policy, 23, Ops.index, .{});
    try t.expectEqual(&output, (try work.syncWait(.{ .allocator = t.failing_allocator })).?[0]);
    for (output, 0..) |v, i| try t.expectEqual(2 * (i + 1), v);
    _ = try ex.just(&output).bulkChunked(ex.sequenced, 1, Ops.chunk, .{}).bulkUnchunked(policy, 1, Ops.index, .{}).syncWait(.{});
    try t.expectEqual(6, output[0]);
    _ = try ex.just(&output).bulkChunked(ex.sequenced, 0, Ops.chunk, .{}).syncWait(.{});
    try t.expectError(error.BadIndex, ex.just(.{}).bulkUnchunked(policy, 8, Ops.fail, .{}).syncWait(.{}));
    const single = ex.parallel(pool.getScheduler(), 1);
    try t.expectError(error.BadIndex, ex.just(.{}).bulkUnchunked(single, 8, Ops.fail, .{}).syncWait(.{}));
    pool.close();
    try t.expectError(error.SchedulerStopped, ex.just(&output).bulkChunked(single, 1, Ops.chunk, .{}).syncWait(.{}));
    try t.expectError(error.SchedulerStopped, work.syncWait(.{}));
}

test "sequenced bulk checks stop once per nonempty lane and copies its callback on each round" {
    const Visit = struct {
        source: *tokens.StopSource,
        visits: *usize,
        index: usize = 0,
        fn done(visits: *usize) bool {
            return visits.* >= 9;
        }
        pub fn call(self: *@This(), i: usize) !void {
            if (i != self.index) return error.StaleCallback;
            self.index += 1;
            self.visits.* += 1;
            if (i == 0) _ = self.source.requestStop();
        }
    };
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var visits: usize = 0;
    const options = .{ .stop_token = source.token(), .allocator = t.failing_allocator };
    const args = .{ .source = &source, .visits = &visits };
    const work = ex.just(.{}).bulkUnchunked(ex.sequenced, 3, Visit, args);
    _ = (try work.syncWait(options)).?;
    try t.expectEqual(3, visits);
    try t.expectEqual(null, try work.syncWait(options));
    _ = (try ex.just(.{}).bulkUnchunked(ex.sequenced, 0, Visit, args).syncWait(options)).?;
    _ = (try work.then(Visit.done, .{&visits}).repeatUntil().syncWait(.{})).?;
    try t.expectEqual(9, visits);
}

test "P3481 empty bulk has no calls, and partitions must be nonempty" {
    const Probe = struct {
        fn check(begin: usize, end: usize, calls: *usize) !void {
            if (begin >= end) return error.EmptyPartition;
            calls.* += 1;
        }
    };
    var calls: usize = 0;
    const work = ex.just(&calls);
    _ = try work.bulkChunked(ex.sequenced, 0, Probe.check, .{}).syncWait(.{});
    _ = try work.bulkChunked(ex.parallel(ex.InlineScheduler{}, 8), 3, Probe.check, .{}).syncWait(.{});
    try t.expectEqual(3, calls);
    var loop: ex.RunLoop = .{};
    loop.finish();
    _ = try work.bulkChunked(ex.parallel(loop.getScheduler(), 3), 0, Probe.check, .{}).syncWait(.{});
    try t.expectEqual(3, calls);
}

test "P3941 affine preserves synchronous sender types without an extra scheduling hop" {
    var loop: ex.RunLoop = .{};
    loop.finish();
    const closed = .{ .start_scheduler = ex.StartScheduler.init(loop.getScheduler()) };
    const immediate = ex.just(21).then(support.double, .{});
    try t.expectEqual(@TypeOf(immediate), @TypeOf(immediate.affine()));
    try t.expectEqual(42, (try immediate.affine().syncWait(closed)).?[0]);
    const all = ex.whenAll(.{ immediate, ex.just(2), ex.just(true) });
    try t.expectEqual(@TypeOf(all), @TypeOf(all.affine()));
    try t.expectEqual(ex.Values(.{ i64, i64, bool }){ 42, 2, true }, (try all.affine().syncWait(closed)).?);
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const mixed = ex.whenAll(.{ immediate, ex.schedule(pool.getScheduler()) });
    try t.expectError(error.SchedulerStopped, mixed.affine().syncWait(closed));
    try t.expectError(error.Original, ex.justError(Empty, error.Original).affine().syncWait(closed));
    try t.expectEqual(null, try ex.justStopped(Empty).affine().syncWait(closed));
    const query = ex.readAllocator().writeEnv(.{ .allocator = t.allocator }).affine();
    try t.expectEqual(t.allocator.ptr, (try query.syncWait(closed)).?[0].ptr);
    try t.expect((try ex.schedule(ex.InlineScheduler{}).affine().syncWait(closed)) != null);
    // A worker completion still needs the return scheduler.
    try t.expectError(error.SchedulerStopped, ex.schedule(pool.getScheduler()).affine().syncWait(closed));
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const shielded = ex.schedule(pool.getScheduler()).unstoppable().affine();
    try t.expect((try shielded.syncWait(.{ .stop_token = stop.token() })) != null);
}

test "P3887 whenAll forwards stop requests without replacing successful or failed completions" {
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const cancelled = .{ .stop_token = stop.token() };
    const pair = ex.whenAll(.{ ex.just(21), ex.just(42) });
    try t.expectEqual(42, (try pair.syncWait(cancelled)).?[1]);
    const failed = ex.whenAll(.{ ex.justStopped(Empty), ex.justError(Empty, error.Failed) });
    try t.expectError(error.Failed, failed.syncWait(cancelled));
    const stopped = ex.whenAll(.{ ex.just(.{}), ex.justStopped(Empty) });
    try t.expectEqual(null, try stopped.syncWait(cancelled));
}

test "synchronous adaptors do not reserve a second result tuple" {
    const Probe = struct {
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(_: *@This(), _: anytype) void {}
        pub fn setStopped(_: *@This()) void {}

        fn size(sender: anytype) usize {
            return @sizeOf(@TypeOf(sender).Operation(*@This()));
        }
        fn sizes(comptime T: type) [5]usize {
            const Call = struct {
                fn produce() T {
                    unreachable; // Only the layout is queried.
                }
                fn index(_: usize, _: T) void {}
                fn chunk(_: usize, _: usize, _: T) void {}
            };
            // The producer has no slot for T. Any change is adaptor storage.
            const source = ex.just(.{}).then(Call.produce, .{});
            return .{
                size(source.retire().retire()),
                size(source.continuesOn(ex.InlineScheduler{})),
                size(source.withStopToken(.{})),
                size(source.bulkChunked(ex.sequenced, 2, Call.chunk, .{})),
                size(source.bulkUnchunked(ex.sequenced, 2, Call.index, .{})),
            };
        }
    };
    try t.expectEqual(Probe.sizes(usize), Probe.sizes(struct { bytes: []const u8, allocator: std.mem.Allocator }));
}

test "P3373 let factories share child storage for independent cleanup-free values" {
    const Big = [512]u8;
    const Work = struct {
        fn next(input: Big) ex.Just(.{Big}) {
            var value = input;
            value[511] += 1;
            return ex.just(value);
        }
    };
    const input: Big = @splat(1);
    const work = ex.just(input).letValue(Work.next, .{});
    const Receiver = struct {
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{Big})) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    const Operation = @TypeOf(work).Operation(*Receiver);
    try t.expect(@sizeOf(Operation) < 2 * @sizeOf(Big));
    const result = (try work.syncWait(.{ .allocator = t.failing_allocator })).?[0];
    try t.expectEqual(1, result[0]);
    try t.expectEqual(2, result[511]);
}

test "readEnv affine exposes the live wait scheduler until submitted work drains" {
    const Probe = struct {
        task: ex.ScheduleTask = .{ .run = run },
        done: bool = false,
        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.done = true;
        }
        fn enqueue(self: *@This(), context: environment.Env) !void {
            try (try context.getStartScheduler()).submit(&self.task);
        }
    };
    var probe: Probe = .{};
    _ = try ex.readEnv().affine().then(Probe.enqueue, .{&probe}).syncWait(.{});
    try t.expect(probe.done);
    probe = .{};
    const work = ex.whenAll(.{ ex.readEnv(), ex.just(.{}) });
    _ = try work.affine().then(Probe.enqueue, .{&probe}).syncWait(.{});
    try t.expect(probe.done);
}

test "synchronous worker completion still needs affine to restore the caller" {
    const Worker = struct {
        pub const Values = ex.Values(.{std.Thread.Id});
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .synchronous;
        };

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: ex.execution.receiver.Receiver(Values, R),
                result: Values = undefined,
                pub fn start(self: *@This()) void {
                    const worker = std.Thread.spawn(.{}, run, .{self}) catch |err| return self.receiver.setValue(err);
                    worker.join();
                }
                fn run(self: *@This()) void {
                    self.result = .{std.Thread.getCurrentId()};
                    self.receiver.setValue(self.result);
                }
            };
        }
        pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
        }
        fn resumed(worker: std.Thread.Id) !std.Thread.Id {
            const here = std.Thread.getCurrentId();
            try t.expect(here != worker);
            return here;
        }
        fn tick(remaining: *usize, _: std.Thread.Id) bool {
            remaining.* -= 1;
            return remaining.* == 0;
        }
    };
    const worker = fluent.asSender(Worker{});
    try t.expectEqual(.synchronous, behavior.timing(@TypeOf(worker), environment.Env));
    try t.expect(!behavior.isInline(@TypeOf(worker), environment.Env));
    const work = worker.affine().then(Worker.resumed, .{});
    try t.expectEqual(std.Thread.getCurrentId(), (try work.syncWait(.{})).?[0]);
    var remaining: usize = 3;
    _ = try worker.then(Worker.tick, .{&remaining}).repeatUntil().syncWait(.{});
    try t.expectEqual(0, remaining);
    var outer: tokens.StopSource = .{};
    defer outer.deinit();
    var added: tokens.StopSource = .{};
    defer added.deinit();
    const merged = worker.withStopToken(added.token());
    try t.expectEqual(.synchronous, behavior.timing(@TypeOf(merged), environment.Env));
    try t.expect(!behavior.isInline(@TypeOf(merged), environment.Env));
    remaining = 3;
    _ = try merged.then(Worker.tick, .{&remaining}).repeatUntil().syncWait(.{ .stop_token = outer.token() });
    try t.expectEqual(0, remaining);
    const joined = ex.whenAll(.{ worker, ex.just(.{}) });
    try t.expect(behavior.isInline(@TypeOf(joined), environment.Env));
    try t.expectEqual(std.Thread.getCurrentId(), (try joined.then(Worker.resumed, .{}).syncWait(.{})).?[0]);
}

test "letAsyncScope prepends token to lexical inputs and waits for spawned work" {
    const Job = struct {
        fn save(result: *i64, value: i64) void {
            result.* = value;
        }
        fn spawn(result: *i64, token: Token, n: i64) !ex.Just(.{i64}) {
            try token.spawn(ex.just(n).then(save, .{result}));
            return ex.just(n + 1);
        }
    };
    var result: i64 = 0;
    const work = ex.just(41).letAsyncScope(Job.spawn, .{&result});
    try t.expectEqual(42, (try work.syncWait(env)).?[0]);
    try t.expectEqual(41, result);
}
