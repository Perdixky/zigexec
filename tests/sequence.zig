const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const t = std.testing;
const support = @import("support.zig");
const Empty = support.Empty;
const Ints = support.Ints;

fn record(log: *i64, digit: i64) i64 {
    log.* = log.* * 10 + digit;
    return log.*;
}

test "sequence is lazy, ordered and concatenates successful tuples" {
    const zero: ex.Sequence(.{}) = ex.sequence(.{});
    try t.expectEqual(ex.Just(.{}), @TypeOf(zero));
    try t.expect((try zero.syncWait(.{})) != null);
    const single: ex.Sequence(.{ex.Just(.{i64})}) = ex.sequence(.{ex.just(4)});
    try t.expectEqual(4, (try single.syncWait(.{})).?[0]);

    var log: i64 = 0;
    const a = ex.just(1).then(record, .{&log});
    const b = ex.just(2).then(record, .{&log});
    const c = ex.just(.{ 3, true });
    const work: ex.Sequence(.{ @TypeOf(a), @TypeOf(b), @TypeOf(c) }) = ex.sequence(.{ a, b, c });
    try t.expectEqual(0, log);
    try t.expectEqual(ex.Values(.{ i64, i64, i64, bool }){ 1, 12, 3, true }, (try work.syncWait(.{})).?);
    try t.expectEqual(12, log);
}

fn cancel(stop: *tokens.StopSource) void {
    _ = stop.requestStop();
}

test "unlessStopRequested observes the token at the step boundary" {
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    const env = .{ .stop_token = stop.token() };
    const check: ex.UnlessStopRequested = ex.unlessStopRequested();
    try t.expect((try check.syncWait(env)) != null);
    var log: i64 = 0;
    const work = ex.sequence(.{
        ex.just(.{}).then(cancel, .{&stop}),
        check,
        ex.just(1).then(record, .{&log}),
    });
    try t.expectEqual(null, try work.syncWait(env));
    try t.expectEqual(0, log);
    try t.expect((try check.unstoppable().syncWait(env)) != null);
    try t.expectEqual(42, (try ex.sequence(.{ ex.just(.{}), ex.just(42) }).syncWait(env)).?[0]);
    try t.expectEqual(null, try check.withStopToken(stop.token()).syncWait(.{}));
}

test "sequence short circuits without overriding earlier errors" {
    var log: i64 = 0;
    const later = ex.just(9).then(record, .{&log});
    const work = ex.sequence(.{ ex.just(1), ex.justError(Empty, error.First), later });
    try t.expectError(error.First, work.syncWait(.{}));
    try t.expectEqual(null, try ex.sequence(.{ ex.justStopped(Empty), later }).syncWait(.{}));
    try t.expectEqual(0, log);
    try t.expectError(error.Last, ex.sequence(.{ ex.just(0), ex.justError(Ints, error.Last) }).syncWait(.{}));
}

const Lookup = union(enum) {
    cached: ex.Just(.{i64}),
    compute: ex.Just(.{i64}).Then(support.double, .{}),
    failed: ex.JustError(.{i64}),
    canceled: ex.JustStopped(.{i64}),
};

fn lookup(hit: bool) ex.VariantSender(Lookup) {
    const branch: Lookup = if (hit) .{ .cached = ex.just(7) } else .{ .compute = ex.just(21).then(support.double, .{}) };
    return ex.variantSender(branch);
}

test "variantSender selects a concrete continuation and preserves a common signature" {
    const V = ex.VariantSender(Lookup);
    try t.expectEqual(Ints, V.Values);
    for ([_]bool{ true, false }) |hit| {
        const work = ex.just(hit).letValue(lookup, .{});
        try t.expectEqual(@as(i64, if (hit) 7 else 42), (try work.syncWait(.{})).?[0]);
    }
    try t.expectError(error.Miss, ex.variantSender(Lookup{ .failed = ex.justError(Ints, error.Miss) }).syncWait(.{}));
    try t.expectEqual(null, try ex.variantSender(Lookup{ .canceled = ex.justStopped(Ints) }).syncWait(.{}));
}

test "variantSender uses whenAny success tags even with nonconsecutive input tags" {
    const Tag = enum(u8) { flag = 5, first = 9, second = 23, fail = 31, stop = 52 };
    const Choice = union(Tag) {
        flag: ex.Just(.{bool}),
        first: ex.Just(.{i64}),
        second: ex.Just(.{i64}),
        fail: ex.JustError(.{i64}),
        stop: ex.JustStopped(.{bool}),
    };
    const variant = ex.variantSender(Choice{ .second = ex.just(42) });
    const result = (try variant.syncWait(.{})).?[0];
    try t.expectEqual(42, result.first[0]);
    try t.expectEqual(2, @typeInfo(@TypeOf(result)).@"union".field_types.len);
    const flag = ex.variantSender(Choice{ .flag = ex.just(true) });
    try t.expect((try ex.whenAll(.{ flag, ex.just(0) }).syncWait(.{})).?[0].flag[0]);
    try t.expectError(error.Bad, ex.variantSender(Choice{ .fail = ex.justError(Ints, error.Bad) }).syncWait(.{}));
    try t.expectEqual(null, try ex.variantSender(Choice{ .stop = ex.justStopped(ex.Values(.{bool})) }).syncWait(.{}));
}

test "sequenceLast releases intermediate permits and transfers the final permit" {
    const Finish = struct {
        fn release(value: ex.sync.Semaphore.Permit) void {
            var permit = value;
            permit.release();
        }
    };
    var sem = try ex.sync.Semaphore.init(1, 1);
    const work = ex.sequenceLast(.{ sem.acquirePermit(), sem.acquirePermit() });
    _ = (try work.then(Finish.release, .{}).syncWait(.{})).?;
    try t.expectEqual(1, sem.available);
}

test "sequenceLast disposes intermediate unique values but transfers the last" {
    const Handle = struct {
        pub const channel_owned = true;
        releases: *usize,
        pub fn deinit(self: *@This()) void {
            self.releases.* += 1;
        }
    };
    const Choice = union(enum) { item: ex.Just(.{Handle}), none: ex.Just(.{}) };
    var count: usize = 0;
    const item = ex.variantSender(Choice{ .item = ex.just(Handle{ .releases = &count }) });
    const work = ex.sequenceLast(.{ item, ex.just(Handle{ .releases = &count }) });
    try t.expect(ex.protocol.completion_behavior.isInline(@TypeOf(work), environment.Env));
    var final = (try work.syncWait(.{})).?[0];
    try t.expectEqual(1, count);
    final.deinit();
    try t.expectEqual(2, count);
}

test "sequence and variantSender reuse storage for large mutually exclusive operations" {
    const Large = struct {
        pub const Values = Ints;
        pub fn Operation(comptime R: type) type {
            return struct {
                scratch: [1024]u8 = undefined,
                receiver: ex.execution.receiver.Receiver(Ints, R),
                output: Ints = .{42},
                pub fn start(self: *@This()) void {
                    self.receiver.setValue(self.output);
                }
            };
        }
        pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
        }
    };
    const Choice = union(enum) { a: Large, b: Large };
    const pick = ex.variantSender(Choice{ .a = .{} });
    const work = ex.sequence(.{ Large{}, pick, Large{} });
    const R = *support.IntCapture;
    try t.expect(@sizeOf(ex.protocol.operation.OperationOf(@TypeOf(work), R)) < 2 * @sizeOf(Large.Operation(R)));
    try t.expectEqual(42, (try work.syncWait(.{})).?[0]);
}

test "inline whenAll stops guarded siblings and preserves the first failure" {
    var log: i64 = 0;
    const work = ex.whenAll(.{
        ex.justError(Ints, error.First),
        ex.just(1).then(record, .{&log}).unlessStopRequested(),
        ex.just(2).then(record, .{&log}),
        ex.justError(Ints, error.Second),
    });
    try t.expectError(error.First, work.syncWait(.{}));
    try t.expectEqual(2, log);
}

test "sequence reports the final scheduler and forwards the parent environment" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const scheduler = pool.getScheduler();
    const Choice = union(enum) { inspect: ex.ReadAllocator, other: ex.Just(.{bool}) };
    const query = ex.variantSender(Choice{ .inspect = ex.readAllocator() });
    const work = ex.sequence(.{ ex.schedule(ex.InlineScheduler{}), query.continuesOn(scheduler) });
    try t.expectEqual(scheduler, ex.getCompletionScheduler(work));
    try t.expectError(error.MissingAllocator, work.syncWait(.{}));
    const result = (try work.syncWait(.{ .allocator = t.failing_allocator })).?[0];
    try t.expectEqual(t.failing_allocator, result.inspect[0]);
}

test "sequence transfers saved handles on success and releases just the initialized prefix on failure" {
    const Handle = struct {
        pub const channel_owned = true;
        count: *usize,
        pub fn deinit(self: *@This()) void {
            self.count.* += 1;
        }
    };
    var count: usize = 0;
    const handle: Handle = .{ .count = &count };
    const work = ex.sequence(.{ ex.just(.{ handle, true }), ex.just(.{}), ex.just(handle) });
    var result = (try work.syncWait(.{})).?;
    try t.expectEqual(0, count);
    try t.expect(result[1]);
    result[0].deinit();
    result[2].deinit();
    try t.expectEqual(2, count);

    const fail = ex.sequence(.{ ex.just(handle), ex.justError(ex.Values(.{Handle}), error.Fail), ex.just(handle) });
    try t.expectError(error.Fail, fail.syncWait(.{}));
    try t.expectEqual(4, count);
    const stop = ex.sequence(.{ ex.just(handle), ex.just(handle), ex.justStopped(ex.Values(.{Handle})) });
    try t.expectEqual(null, try stop.syncWait(.{}));
    try t.expectEqual(6, count);
}

test "whenAll still starts unguarded children with a pre-stopped parent" {
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const env = .{ .stop_token = stop.token() };
    var log: i64 = 0;
    const guarded = ex.just(1).then(record, .{&log}).unlessStopRequested();
    const other = ex.just(2).then(record, .{&log});
    try t.expectEqual(null, try ex.whenAll(.{ guarded, other }).syncWait(env));
    try t.expectEqual(2, log);
    try t.expectEqual(21, (try guarded.unstoppable().syncWait(env)).?[0]);
    try t.expectError(error.Child, ex.justError(Ints, error.Child).unlessStopRequested().syncWait(.{}));
    try t.expectEqual(null, try ex.justStopped(Ints).unlessStopRequested().unstoppable().syncWait(.{}));
    try t.expectEqual(ex.Values(.{ i64, i64 }){ 3, 4 }, (try ex.whenAll(.{ ex.just(3), ex.just(4) }).syncWait(env)).?);
}

test "sequence uses the preceding completion scheduler and preserves it over inline work" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const scheduler = pool.getScheduler();
    const work = ex.sequence(.{ ex.schedule(scheduler), ex.just(4), ex.readEnv() });
    const result = (try work.syncWait(.{ .start_scheduler = ex.StartScheduler.init(ex.InlineScheduler{}) })).?;
    try t.expectEqual(4, result[0]);
    try t.expectEqual(ex.StartScheduler.init(scheduler), result[1].start_scheduler.?);
}

test "continuesOn hides an unknown start location on the delivery hop only" {
    const Probe = struct {
        seen: *?environment.Env,

        fn capture(seen: *?environment.Env, env: environment.Env) void {
            seen.* = env;
        }
        pub fn schedule(self: @This()) ex.ReadEnv.Then(capture, .{*?environment.Env}) {
            return ex.readEnv().then(capture, .{self.seen});
        }
    };
    var seen: ?environment.Env = null;
    var source: tokens.StopSource = .{};
    defer source.deinit();
    const outer = ex.StartScheduler.init(ex.InlineScheduler{});
    const result = (try ex.readEnv().continuesOn(Probe{ .seen = &seen }).syncWait(.{
        .allocator = t.allocator,
        .start_scheduler = outer,
        .stop_token = source.token(),
    })).?;
    try t.expectEqual(outer, result[0].start_scheduler.?);
    try t.expectEqual(null, seen.?.start_scheduler);
    try t.expectEqual(t.allocator, seen.?.allocator.?);
    _ = source.requestStop();
    try t.expect(seen.?.stop_token.stopRequested());
}

test "variantSender queries the active handle when scheduler types agree" {
    const S = ex.RunLoop.Scheduler.Schedule;
    const Choice = union(enum) { left: S, right: S };
    var left: ex.RunLoop = .{};
    var right: ex.RunLoop = .{};
    for ([_]Choice{ .{ .left = left.getScheduler().schedule() }, .{ .right = right.getScheduler().schedule() } }, 0..) |branch, i| {
        const selected = ex.variantSender(branch);
        const expected = if (i == 0) left.getScheduler() else right.getScheduler();
        try t.expectEqual(expected, ex.getCompletionScheduler(selected.unlessStopRequested()));
    }
}

test "owned permit survives recycling its operation and returns on a later error" {
    var sem = try ex.sync.Semaphore.init(1, 1);
    var permit = (try ex.sequence(.{ sem.acquireOwnedPermit(), ex.just(true) }).syncWait(.{})).?[0];
    try t.expectEqual(0, sem.available);
    permit.deinit();
    try t.expectEqual(1, sem.available);
    const failed = ex.sequence(.{ sem.acquireOwnedPermit(), ex.justError(Empty, error.Failed) });
    try t.expectError(error.Failed, failed.syncWait(.{}));
    try t.expectEqual(1, sem.available);
}
