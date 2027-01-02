const std = @import("std");
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const environment = ex.protocol.environment;
const operation_contract = ex.protocol.operation;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const fluent = ex.execution.sender;
const t = std.testing;
const Empty = ex.Values(.{});
const Loop = ex.RunLoop.Scheduler;
const Scheduled = ex.Schedule(Loop);
const Just = ex.Just(.{});
const Failed = ex.JustError(.{});
const Stopped = ex.JustStopped(.{});

test "channel overrides are per property, lazy and distinct from unknown" {
    const S = struct {
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .asynchronous;
            pub const affinity: behavior.Affinity = .same_thread;
            pub const err = struct {
                pub fn timing(comptime E: type) behavior.Timing {
                    return if (E == environment.Env) .synchronous else .unknown;
                }
            };
            pub const stopped = .never;
        };
    };
    const Lazy = struct {
        pub const CompletionBehavior = struct {
            pub const timing = @compileError("shadowed common timing");
            pub const value = struct {
                pub const timing = .deferred;
                pub const affinity = @compileError("unrelated property");
            };
            pub const err = .never;
            pub const stopped = .never;
        };
    };
    comptime {
        try t.expectEqual(.asynchronous, behavior.ChannelOf(S, environment.Env, .value).timing);
        try t.expectEqual(.synchronous, behavior.ChannelOf(S, environment.Env, .err).timing);
        try t.expectEqual(.same_thread, behavior.ChannelOf(S, environment.Env, .err).affinity);
        try t.expectEqual(.unknown, behavior.ChannelOf(S, void, .err).timing);
        try t.expectEqual(.unknown, behavior.timing(S, environment.Env));
        try t.expectEqual(.same_thread, behavior.affinity(S, environment.Env));
        try t.expect(!behavior.ChannelOf(S, environment.Env, .stopped).reachable);
        try t.expect(behavior.ChannelOf(struct {}, void, .err).reachable);
        try t.expectEqual(.deferred, behavior.timing(Lazy, environment.Env));
    }
}

test "accepted tasks and rejected submissions have different guarantees" {
    comptime {
        for (.{ Loop, ex.ThreadPool.Scheduler, ex.IoUring.Scheduler }) |Scheduler| {
            const S = ex.Schedule(Scheduler);
            try t.expectEqual(.asynchronous, behavior.ChannelOf(S, environment.Env, .value).timing);
            try t.expectEqual(.asynchronous, behavior.ChannelOf(S, environment.Env, .stopped).timing);
            try t.expectEqual(.synchronous, behavior.ChannelOf(S, environment.Env, .err).timing);
            try t.expectEqual(.same_thread, behavior.ChannelOf(S, environment.Env, .err).affinity);
            try t.expectEqual(.unknown, behavior.timing(S, environment.Env));
            try t.expect(!behavior.ChannelOf(S, environment.UnstoppableEnv, .stopped).reachable);
            try t.expect(!behavior.ChannelOf(ex.Unstoppable(S), environment.Env, .stopped).reachable);
        }
        try t.expect(!behavior.ChannelOf(ex.Schedule(ex.InlineScheduler), void, .err).reachable);
        try t.expect(!behavior.ChannelOf(ex.Schedule(ex.TrampolineScheduler), void, .err).reachable);
        try t.expect(!behavior.ChannelOf(Just, void, .err).reachable);
        try t.expect(!behavior.ChannelOf(Failed, void, .value).reachable);
        try t.expect(!behavior.ChannelOf(Stopped, void, .value).reachable);
    }
}

fn fail() error{SchedulerStopped}!void {
    return error.SchedulerStopped;
}
fn recover(_: anyerror) void {}
fn recoverStopped() void {}
fn launch() Scheduled {
    unreachable;
}
fn retryWork(_: anyerror) Scheduled {
    unreachable;
}
fn fallibleFactory() error{BadFactory}!Scheduled {
    unreachable;
}

test "mapping and recovery route only the selected channel" {
    comptime {
        const Mapped = Scheduled.Then(fail, .{});
        try t.expectEqual(.unknown, behavior.ChannelOf(Mapped, environment.Env, .err).timing);
        try t.expectEqual(.unknown, behavior.ChannelOf(Mapped, environment.Env, .err).affinity);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(Mapped, environment.Env, .value).timing);
        const Recovered = Scheduled.UponError(recover, .{});
        try t.expect(!behavior.ChannelOf(Recovered, void, .err).reachable);
        try t.expectEqual(.unknown, behavior.ChannelOf(Recovered, environment.Env, .value).timing);
        const Resumed = Scheduled.UponStopped(recoverStopped, .{});
        try t.expect(!behavior.ChannelOf(Resumed, void, .stopped).reachable);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(Resumed, environment.Env, .value).timing);
        const Converted = ex.StoppedAsError(Scheduled);
        try t.expect(!behavior.ChannelOf(Converted, void, .stopped).reachable);
        try t.expectEqual(.unknown, behavior.ChannelOf(Converted, environment.Env, .err).timing);
        try t.expectEqual(.synchronous, behavior.ChannelOf(Converted, environment.UnstoppableEnv, .err).timing);
        const Optional = ex.StoppedAsOptional(ex.JustStopped(.{i32}));
        try t.expect(behavior.ChannelOf(Optional, void, .value).reachable);
        try t.expect(!behavior.ChannelOf(Optional, void, .stopped).reachable);
    }
}

test "success chains, early exits, transfer overrides and alternatives" {
    comptime {
        const Start = ex.StartsOn(Loop, Failed);
        const Hop = ex.ContinuesOn(Failed, Loop);
        try t.expect(!behavior.ChannelOf(Start, environment.Env, .value).reachable);
        try t.expectEqual(.unknown, behavior.ChannelOf(Start, environment.Env, .err).timing);
        try t.expectEqual(.unknown, behavior.ChannelOf(Hop, environment.Env, .err).timing);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(Hop, environment.Env, .stopped).timing);
        const FromStop = ex.ContinuesOn(Stopped, Loop);
        try t.expectEqual(.synchronous, behavior.ChannelOf(FromStop, environment.Env, .err).timing);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(FromStop, environment.Env, .stopped).timing);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(ex.ContinuesOn(Just, Loop), environment.Env, .value).timing);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(ex.StartsOn(Loop, Just), environment.Env, .value).timing);
        try t.expectEqual(.unknown, behavior.ChannelOf(ex.StartsOn(Loop, Scheduled), environment.Env, .value).timing);
        try t.expect(behavior.isInline(ex.Sequence(.{ Failed, Scheduled }), environment.Env));
        try t.expect(behavior.isInline(Failed.LetValue(launch, .{}), environment.Env));
        try t.expect(behavior.isInline(Just.LetError(retryWork, .{}), environment.Env));
        try t.expect(behavior.isInline(Just.LetStopped(launch, .{}), environment.Env));
        for (.{ Just.LetValue(fallibleFactory, .{}), Failed.LetError(retryWork, .{}), Stopped.LetStopped(launch, .{}), ex.SequenceLast(.{ Just, Scheduled }) }) |S| {
            try t.expectEqual(.asynchronous, behavior.ChannelOf(S, environment.Env, .value).timing);
            try t.expectEqual(.synchronous, behavior.ChannelOf(S, environment.Env, .err).timing);
        }
        const Choice = ex.VariantSender(union(enum) { one: Failed, two: Scheduled });
        try t.expectEqual(.asynchronous, behavior.ChannelOf(Choice, environment.Env, .value).timing);
        try t.expectEqual(.same_thread, behavior.ChannelOf(Choice, environment.Env, .err).affinity);
        try t.expectEqual(.unknown, behavior.timing(Choice, environment.Env));
    }
}

const Target = struct {
    pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(_: *@This(), _: anyerror!Empty) void {}
    pub fn setStopped(_: *@This()) void {}
};

test "whenAll separates the first error claim from the remaining arrivals" {
    comptime {
        const Safe = ex.WhenAll(.{ Scheduled, Scheduled });
        const Failing = Scheduled.Then(fail, .{});
        const Racy = ex.WhenAll(.{ Failing, Failing });
        try t.expect(@FieldType(operation_contract.OperationOf(Safe, *Target), "claimed") == void);
        try t.expect(@FieldType(operation_contract.OperationOf(Racy, *Target), "claimed") == std.atomic.Value(bool));
        try t.expectEqual(.unknown, behavior.ChannelOf(Safe, environment.UnstoppableEnv, .err).timing);
        const Local = ex.Schedule(ex.TrampolineScheduler);
        const LocalGroup = ex.WhenAll(.{ Local, Local });
        try t.expect(@FieldType(operation_contract.OperationOf(LocalGroup, *Target), "failure") == void);
        try t.expectEqual(.same_thread, behavior.affinity(LocalGroup, environment.UnstoppableEnv));
        try t.expectEqual(.unknown, behavior.affinity(LocalGroup, environment.Env));
        try t.expect(!behavior.ChannelOf(ex.WhenAll(.{ Failed, Stopped }), environment.Env, .stopped).reachable);
        const Race = ex.WhenAny(ex.Values(.{ Local, Local }));
        try t.expect(@FieldType(operation_contract.OperationOf(Race, *Target), "winner") == usize);
        try t.expect(behavior.isInline(ex.WhenAny(ex.Values(.{ Just, Just })), environment.Env));
        const Joined = ex.WhenAny(ex.Values(.{ Just, Scheduled }));
        try t.expect(!behavior.ChannelOf(Joined, environment.Env, .err).reachable);
        try t.expectEqual(.unknown, behavior.timing(Joined, environment.Env));
        try t.expect(!behavior.ChannelOf(Joined, environment.UnstoppableEnv, .stopped).reachable);
    }
}

fn ExpectScheduler(comptime Scheduler: type) type {
    return struct {
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Empty, R),
                pub fn start(self: *@This()) void {
                    const env = self.receiver.getEnv();
                    if (environment.StartSchedulerOf(@TypeOf(env)) != Scheduler) return self.receiver.setValue(error.LostScheduler);
                    _ = env.getStartScheduler() catch |err| return self.receiver.setValue(err);
                    self.receiver.setValue(.{});
                }
            };
        }
        pub fn connectInto(_: @This(), out: anytype, r: anytype) void {
            out.* = .{ .receiver = .init(r) };
        }
    };
}

test "concrete start scheduler survives private tokens, overrides and sequence" {
    const inline_scheduler = ex.InlineScheduler{};
    const check = fluent.asSender(ExpectScheduler(ex.InlineScheduler){});
    const local = fluent.asSender(ExpectScheduler(Loop){});
    _ = try local.syncWait(.{});
    var shared = try check.splitWithScheduler(t.allocator, inline_scheduler);
    defer shared.deinit();
    _ = try shared.sender().syncWait(.{});
    _ = try check.syncWait(.{ .start_scheduler = inline_scheduler });
    _ = try check.writeEnv(.{ .start_scheduler = inline_scheduler }).syncWait(.{});
    _ = try ex.whenAll(.{ check.unstoppable(), check.withStopToken(.{}) }).startsOn(inline_scheduler).syncWait(.{});
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    _ = try ex.sequence(.{ ex.schedule(pool.getScheduler()), ex.just(.{}), ExpectScheduler(ex.ThreadPool.Scheduler){} }).syncWait(.{});
    const Work = ex.On(ex.InlineScheduler, Just);
    const Typed = environment.Environment(tokens.NeverStopToken, ex.InlineScheduler);
    try t.expect(behavior.isInline(Work, Typed));
    try t.expectEqual(.unknown, behavior.timing(Work, environment.UnstoppableEnv));
}

fn here() std.Thread.Id {
    return std.Thread.getCurrentId();
}
fn errorHere(e: anyerror) std.Thread.Id {
    if (e != error.SchedulerStopped) @panic("unexpected error");
    return here();
}
fn failOnWorker() error{SchedulerStopped}!std.Thread.Id {
    return error.SchedulerStopped;
}

test "the scheduler is a submission target, not a promise to return to a thread" {
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const caller = here();
    const s = ex.schedule(pool.getScheduler());
    const worker = (try s.then(here, .{}).syncWait(.{})).?[0];
    try t.expect(caller != worker);
    const back = s.affine().then(here, .{});
    try t.expectEqual(caller, (try back.syncWait(.{})).?[0]);
    try t.expectEqual(worker, (try back.syncWait(.{ .start_scheduler = ex.InlineScheduler{} })).?[0]);
    var loop: ex.RunLoop = .{};
    loop.finish();
    try t.expectEqual(worker, (try back.uponError(errorHere, .{}).syncWait(.{ .start_scheduler = loop.getScheduler() })).?[0]);
    const mixed = s.then(failOnWorker, .{}).uponError(errorHere, .{});
    try t.expectEqual(worker, (try mixed.syncWait(.{})).?[0]);
    pool.close();
    try t.expectEqual(caller, (try mixed.syncWait(.{})).?[0]);
}

test "only paths that retire a suspending operation lose timing and affinity" {
    const Resource = struct {
        pub const Values = Empty;
        pub const CompletionBehavior = struct {
            pub const timing = .synchronous;
            pub const affinity = .same_thread;
            pub const stopped = .never;
        };
        pub fn Operation(comptime _: type) type {
            return struct {
                pub fn start(_: *@This()) void {
                    unreachable;
                }
                pub fn deinit(_: *@This()) Just {
                    unreachable;
                }
            };
        }
        pub fn connectInto(_: @This(), _: anytype, _: anytype) void {
            unreachable;
        }
    };
    comptime {
        const Bound = fluent.Sender(Resource).LetValue(launch, .{});
        try t.expectEqual(.unknown, behavior.ChannelOf(Bound, environment.Env, .value).timing);
        const Tail = ex.Sequence(.{ Just, Resource });
        try t.expectEqual(.synchronous, behavior.ChannelOf(Tail, environment.Env, .value).timing);
        try t.expectEqual(.unknown, behavior.ChannelOf(Tail, environment.Env, .err).timing);
        try t.expect(!behavior.ChannelOf(Tail, environment.Env, .stopped).reachable);
        const Prefix = ex.Sequence(.{ Resource, Just });
        try t.expectEqual(.unknown, behavior.ChannelOf(Prefix, environment.Env, .value).affinity);
        try t.expectEqual(.unknown, behavior.timing(ex.Retire(Resource), environment.Env));
        try t.expect(behavior.isInline(ex.Retire(Just), environment.Env));
    }
}

test "a synchronous predecessor can pump a queued successor before returning" {
    const Pump = struct {
        pub const Values = Empty;
        pub const CompletionBehavior = struct {
            pub const timing = .synchronous;
            pub const affinity = .same_thread;
            pub const stopped = .never;
            pub const err = .never;
        };
        loop: *ex.RunLoop,
        pub fn Operation(comptime R: type) type {
            return struct {
                loop: *ex.RunLoop,
                receiver: receivers.Receiver(Empty, R),
                pub fn start(self: *@This()) void {
                    const loop = self.loop;
                    self.receiver.setValue(.{});
                    loop.finish();
                    loop.run();
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
            out.* = .{ .receiver = .init(r), .loop = self.loop };
        }
    };
    var loop: ex.RunLoop = .{};
    const Probe = struct {
        fn mark(seen: *bool) void {
            seen.* = true;
        }
    };
    var seen = false;
    var work = fluent.asSender(Pump{ .loop = &loop }).continuesOn(loop.getScheduler()).then(Probe.mark, .{&seen});
    try t.expectEqual(.unknown, behavior.ChannelOf(@TypeOf(work), environment.UnstoppableEnv, .value).timing);
    var r: Target = .{};
    var op: connections.Connection(@TypeOf(work), *Target) = undefined;
    connections.connectInto(&op, &work, &r);
    defer ex.execution.cleanup.cleanupOperation(&op);
    op.start();
    try t.expect(seen);
}

test "success chain skips unreachable suffixes and preserves a guaranteed queue hop" {
    const Async = struct {
        pub const CompletionBehavior = struct {
            pub const timing = .asynchronous;
        };
    };
    comptime {
        try t.expectEqual(.asynchronous, behavior.Timing.chain(&.{ Just, Async }, void));
        try t.expectEqual(.asynchronous, behavior.Timing.chain(&.{ Async, Just }, void));
        try t.expectEqual(.synchronous, behavior.Timing.chain(&.{ Failed, Async }, void));
        try t.expectEqual(.unknown, behavior.Timing.chain(&.{ Async, Async }, void));
        const Guarded = Scheduled.UnlessStopRequested;
        try t.expectEqual(.asynchronous, behavior.ChannelOf(Guarded, environment.Env, .value).timing);
        try t.expectEqual(.unknown, behavior.ChannelOf(Guarded, environment.Env, .stopped).timing);
        try t.expect(!behavior.ChannelOf(Guarded, environment.UnstoppableEnv, .stopped).reachable);
    }
}

test "bulk adds cancellation and callback failure only on the value path" {
    const F = struct {
        fn apply(_: usize) error{Failed}!void {}
    };
    comptime {
        const Bulk = Scheduled.Bulk(F.apply, .{});
        try t.expectEqual(.unknown, behavior.ChannelOf(Bulk, environment.Env, .err).timing);
        try t.expectEqual(.asynchronous, behavior.ChannelOf(Bulk, environment.Env, .stopped).timing);
        try t.expect(!behavior.ChannelOf(Bulk, environment.UnstoppableEnv, .stopped).reachable);
        try t.expect(!behavior.ChannelOf(Failed.Bulk(F.apply, .{}), environment.Env, .stopped).reachable);
    }
}

test "affine can omit a hop when the concrete environment supplies the proof" {
    const Local = struct {
        pub const Values = Empty;
        pub const CompletionBehavior = struct {
            pub const timing = .synchronous;
            pub fn affinity(comptime E: type) behavior.Affinity {
                return if (E != void and @FieldType(E, "stop_token") == tokens.NeverStopToken) .same_thread else .unknown;
            }
        };
        pub fn Operation(comptime R: type) type {
            return Just.Operation(R);
        }
        pub fn connectInto(_: @This(), out: anytype, r: anytype) void {
            out.* = .{ .receiver = .init(r), .payload = .{} };
        }
    };
    const A = ex.Affine(Local);
    try t.expect(!behavior.preservesContext(Local, void));
    try t.expectEqual(operation_contract.OperationOf(Local, *Target), operation_contract.OperationOf(A, *Target));
    var closed: ex.RunLoop = .{};
    closed.finish();
    _ = try fluent.asSender(Local{}).affine().syncWait(.{ .start_scheduler = closed.getScheduler() });
}
