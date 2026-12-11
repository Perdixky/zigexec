const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;
const support = @import("support.zig");
const Empty = support.Empty;
const alloc_env: ex.Env = .{ .allocator = t.allocator };

fn double(v: i64) i64 {
    return v * 2;
}

fn makeFutureTask(scope: *ex.CountingScope) !ex.SpawnFuture(ex.Just(.{i64}), ex.CountingScope.Token).Then(double, .{}) {
    var fut = try ex.spawnFuture(ex.just(@as(i64, 21)), scope.getToken(), alloc_env);
    defer fut.deinit();
    return fut.move().then(double, .{});
}

test "spawnFuture delivers synchronous and asynchronous values, errors, and stops" {
    const pool = try ex.ThreadPool.init(t.allocator, 2);
    defer pool.deinit();
    var scope: ex.CountingScope = .{};
    defer scope.deinit();

    // Synchronous value returned from helper function via value-owning one-shot Sender.
    const sync_task = try makeFutureTask(&scope);
    try t.expectEqual(42, (try sync_task.syncWait(.{})).?[0]);

    // Asynchronous value on thread pool, composed with whenAll.
    var f1 = try ex.spawnFuture(ex.just(@as(i64, 10)).startsOn(pool.getScheduler()), scope.getToken(), alloc_env);
    errdefer f1.deinit();
    var f2 = try ex.spawnFuture(ex.just(@as(i64, 32)).startsOn(pool.getScheduler()), scope.getToken(), alloc_env);
    errdefer f2.deinit();
    const pair = (try ex.whenAll(.{ f1, f2 }).syncWait(.{})).?;
    try t.expectEqual(10, pair[0]);
    try t.expectEqual(32, pair[1]);

    // Error propagation.
    const err_fut = try ex.spawnFuture(ex.justError(ex.Values(.{i64}), error.Boom).startsOn(pool.getScheduler()), scope.getToken(), alloc_env);
    try t.expectError(error.Boom, err_fut.syncWait(.{}));

    // Stopped propagation.
    const stopped_fut = try ex.spawnFuture(ex.justStopped(ex.Values(.{i64})), scope.getToken(), alloc_env);
    try t.expectEqual(null, try stopped_fut.syncWait(.{}));

    _ = try scope.join().syncWait(.{});
}

test "spawnFuture returns stopped without allocating when scope is already closed" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    scope.close();

    // Even with no allocator in env, a closed scope produces a stopped future without allocating.
    const fut = try ex.spawnFuture(ex.just(@as(i64, 7)), scope.getToken(), .{});
    try t.expectEqual(null, try fut.syncWait(.{}));
    _ = try scope.join().syncWait(.{});
}

test "spawnFuture forwards consumer stop token and supports abandoning via deinit" {
    const pool = try ex.ThreadPool.init(t.allocator, 2);
    defer pool.deinit();

    // 1. Consumer stop_token forwards cancellation to spawned work.
    {
        var scope: ex.CountingScope = .{};
        defer scope.deinit();
        var consumer_stop: ex.StopSource = .{};
        defer consumer_stop.deinit();
        var entered: support.Event = .{};

        const fut = try ex.spawnFuture(
            ex.asSender(support.AwaitStop{ .entered = &entered }).startsOn(pool.getScheduler()),
            scope.getToken(),
            alloc_env,
        );
        const Stopper = struct {
            fn run(ev: *support.Event, s: *ex.StopSource) void {
                ev.wait();
                _ = s.requestStop();
            }
        };
        const thread = try std.Thread.spawn(.{}, Stopper.run, .{ &entered, &consumer_stop });
        defer thread.join();
        try t.expectEqual(null, try fut.syncWait(.{ .stop_token = consumer_stop.token() }));
        _ = try scope.join().syncWait(.{});
    }

    // 2. Unconsumed future deinit() cancels background work and releases association on join.
    {
        var scope: ex.CountingScope = .{};
        defer scope.deinit();
        var fut = try ex.spawnFuture(
            ex.asSender(support.AwaitStop{}).startsOn(pool.getScheduler()),
            scope.getToken(),
            alloc_env,
        );
        fut.deinit();
        _ = try scope.join().syncWait(.{});
    }
}

test "spawnFuture preserves can_error=false for infallible senders" {
    const Future = ex.SpawnFuture(ex.Just(.{i64}), ex.CountingScope.Token);
    try t.expect(!Future.can_error);
    try t.expect(Future.one_shot);
}
