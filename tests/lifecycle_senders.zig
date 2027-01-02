const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const operation_contract = ex.protocol.operation;
const sender_contract = ex.protocol.sender;
const tokens = ex.protocol.stop_token;
const lifetime = ex.execution.cleanup;
const connections = ex.execution.connect;
const fluent = ex.execution.sender;
const t = std.testing;
const support = @import("support.zig");
const Empty = support.Empty;

const Log = struct {
    token: tokens.StopToken,
    rounds: usize = 0,
    events: usize = 0,
    addresses: [2]usize = undefined,
    pending: ?*ex.ScheduleTask = null,

    fn record(self: *Log, digit: usize) void {
        self.events = self.events * 10 + digit;
    }
    fn advance(self: *Log) void {
        const after = self.pending.?;
        self.pending = null;
        after.run(after);
    }
    pub fn getEnv(self: *Log) environment.Env {
        return .{ .allocator = t.allocator, .stop_token = self.token };
    }
    pub fn setValue(self: *Log, result: error{}!Empty) void {
        _ = result catch unreachable;
        self.record(5);
    }
    pub fn setStopped(self: *Log) void {
        self.record(6);
    }
};

// Each hook completes inline but its own deinit sender waits for a gate.
fn Stage(comptime index: usize, comptime size: usize) type {
    return struct {
        log: *Log,
        pub const Values = Empty;

        pub fn Operation(comptime R: type) type {
            return struct {
                log: *Log,
                target: R,
                bytes: [size]u8 = undefined,
                pub fn start(self: *@This()) void {
                    const env: environment.UnstoppableEnv = self.target.getEnv();
                    std.safety.assert(env.allocator.?.ptr == t.allocator.ptr);
                    self.log.addresses[index] = @intFromPtr(self);
                    self.bytes[size - 1] = 42;
                    self.log.record(2 * index + 1);
                    self.target.setValue(Empty{});
                }
                pub fn deinit(self: *@This()) support.HookSender(@This()) {
                    return .{ .owner = self };
                }
                pub fn submitHook(self: *@This(), after: *ex.ScheduleTask) void {
                    std.safety.assert(self.bytes[size - 1] == 42);
                    std.safety.assert(self.log.pending == null);
                    self.log.record(2 * index + 2);
                    self.log.pending = after;
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, target: anytype) void {
            out.* = .{ .log = self.log, .target = target };
        }
    };
}

const Round = struct {
    log: *Log,
    pub const Values = ex.Values(.{bool});
    pub fn Operation(comptime R: type) type {
        return struct {
            log: *Log,
            receiver: ex.execution.receiver.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                self.log.rounds += 1;
                self.receiver.setValue(.{self.log.rounds == 2});
            }
            pub fn reset(self: *@This()) Stage(0, 1024) {
                return .{ .log = self.log };
            }
            pub fn deinit(self: *@This()) Stage(1, 1536) {
                return .{ .log = self.log };
            }
        };
    }
    pub fn connectInto(self: Round, out: anytype, target: anytype) void {
        out.* = .{ .log = self.log, .receiver = .init(target) };
    }
};

test "reset and deinit share one slot through nested sender cleanup, including cancellation" {
    const Op = operation_contract.OperationOf(Round, *Log);
    try t.expect(sender_contract.isSender(lifetime.ResetResult(Op)));
    try t.expect(sender_contract.isSender(lifetime.DeinitResult(Op)));

    for ([_]bool{ false, true }) |cancel| {
        var stop: tokens.StopSource = .{};
        defer stop.deinit();
        var log: Log = .{ .token = stop.token() };
        var work = fluent.asSender(Round{ .log = &log }).repeatUntil();
        var op: connections.Connection(@TypeOf(work), *Log) = undefined;
        try t.expect(@sizeOf(@TypeOf(op.child)) < 1024 + 1536);
        connections.connectInto(&op, &work, &log);
        op.start();
        try t.expectEqual(12, log.events);
        try t.expectEqual(1, log.rounds);
        if (cancel) _ = stop.requestStop();
        log.advance();
        try t.expectEqual(1234, log.events);
        try t.expectEqual(log.addresses[0], log.addresses[1]);
        try t.expectEqual(@as(usize, if (cancel) 1 else 2), log.rounds);
        log.advance();
        try t.expectEqual(@as(usize, if (cancel) 12346 else 12345), log.events);
        _ = try op.deinit().syncWait(.{});
        try t.expect(log.pending == null);
    }
}

test "nested explicit hooks share one active hook and keep their own receivers" {
    const Receiver = struct {
        log: *Log,
        pub fn getEnv(self: @This()) environment.Env {
            self.log.record(1);
            return self.log.getEnv();
        }
        pub fn setValue(_: @This(), _: error{}!Round.Values) void {
            unreachable;
        }
        pub fn setStopped(_: @This()) void {
            unreachable;
        }
    };
    const Child = operation_contract.OperationOf(Round, Receiver);
    const Pair = struct {
        const Children = @Tuple(&.{ Child, Child });
        children: Children = undefined,
        pub fn deinit(self: *@This()) lifetime.DeinitAllResult(*Children) {
            return lifetime.cleanupOperations(&self.children);
        }
    };
    const Root = struct {
        pair: Pair = .{},
        pub fn deinit(self: *@This()) lifetime.DeinitResult(Pair) {
            return lifetime.cleanupOperation(&self.pair);
        }
    };
    var root: Root = .{};
    var first: Log = .{ .token = .{} };
    var second: Log = .{ .token = .{} };
    var final: Log = .{ .token = .{} };
    inline for (.{ &first, &second }, 0..) |log, i| {
        var sender = fluent.asSender(Round{ .log = log });
        sender.connectInto(&root.pair.children[i], Receiver{ .log = log });
    }
    var cleanup = lifetime.cleanupOperation(&root);
    var release: connections.Connection(@TypeOf(cleanup), *Log) = undefined;
    try t.expect(@sizeOf(@TypeOf(release.child)) < 2 * 1536);
    connections.connectInto(&release, &cleanup, &final);
    release.start();
    try t.expectEqual(134, first.events);
    try t.expectEqual(0, second.events);
    first.advance();
    try t.expectEqual(134, second.events);
    try t.expectEqual(first.addresses[1], second.addresses[1]);
    try t.expectEqual(0, final.events);
    second.advance();
    try t.expectEqual(5, final.events);
    lifetime.cleanupOperation(&release);
}

test "unstarted connection returns a lazy cleanup sender with the original shielded environment" {
    const Work = struct {
        log: *Log,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            _ = R;
            return struct {
                log: *Log,
                pub fn start(_: *@This()) void {
                    unreachable;
                }
                pub fn deinit(self: *@This()) ex.ReadEnv.Then(check, .{*Log}) {
                    return ex.readEnv().then(check, .{self.log});
                }
                fn check(log: *Log, env: environment.Env) void {
                    std.safety.assert(!env.stop_token.stopPossible());
                    std.safety.assert(env.allocator.?.ptr == t.allocator.ptr);
                    log.record(1);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, _: anytype) void {
            out.* = .{ .log = self.log };
        }
    };
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    var log: Log = .{ .token = stop.token() };
    var work: Work = .{ .log = &log };
    var op: connections.Connection(Work, *Log) = undefined;
    connections.connectInto(&op, &work, &log);
    const cleanup = op.deinit();
    try t.expectEqual(0, log.events);
    _ = try cleanup.then(finish, .{&log}).syncWait(.{});
    try t.expectEqual(12, log.events);
}

fn finish(log: *Log) void {
    log.record(2);
}

test "no sender storage for synchronous and missing hooks" {
    const Sync = struct {
        pub fn deinit(_: *@This()) void {}
        pub const reset = deinit;
    };
    try t.expect(operation_contract.hasReset(Sync) and lifetime.ResetResult(Sync) == void);
    try t.expect(operation_contract.hasDeinit(Sync) and lifetime.DeinitResult(Sync) == void);
    try t.expect(!operation_contract.hasReset(struct {}));
    var sync: Sync = .{};
    var plain: struct {} = .{};
    try t.expect(@TypeOf(lifetime.cleanupOperation(&sync)) == void);
    try t.expect(@TypeOf(lifetime.cleanupOperations(.{ &sync, &plain })) == void);
    lifetime.cleanupOperation(&plain);
    lifetime.resetOperation(&plain);
}

test "optional hooks disappear independently and an explicit void hook still runs" {
    const ResetOnly = struct {
        count: usize = 0,
        pub const deinit = null;
        pub fn reset(self: *@This()) void {
            self.count += 1;
        }
    };
    const CleanupOnly = struct {
        count: usize = 0,
        pub const reset = null;
        pub fn deinit(self: *@This()) void {
            self.count += 1;
        }
    };
    var a: ResetOnly = .{};
    var b: CleanupOnly = .{};
    try t.expect(!operation_contract.hasDeinit(ResetOnly));
    try t.expect(!operation_contract.hasReset(CleanupOnly));
    lifetime.resetOperations(.{ &a, &b });
    try t.expectEqual(1, a.count);
    try t.expectEqual(0, b.count);
    lifetime.cleanupOperations(.{ &a, &b });
    try t.expectEqual(1, a.count);
    try t.expectEqual(1, b.count);
}

test "parent chooses independent reset and cleanup order and skips unowned fields" {
    const Child = struct {
        log: *Log,
        id: usize,

        pub fn reset(self: *@This()) void {
            self.log.record(self.id);
        }
        pub fn deinit(self: *@This()) support.HookSender(@This()) {
            return .{ .owner = self };
        }
        pub fn submitHook(self: *@This(), task: *ex.ScheduleTask) void {
            std.safety.assert(self.log.pending == null);
            self.log.record(self.id);
            self.log.pending = task;
        }
    };
    const Parent = struct {
        first: Child,
        second: Child,
        ignored: Child,
        const Parts = @Tuple(&.{ *Child, *Child });

        pub fn reset(self: *@This()) lifetime.ResetAllResult(Parts) {
            return lifetime.resetOperations(.{ &self.first, &self.second });
        }
        pub fn deinit(self: *@This()) lifetime.DeinitAllResult(Parts) {
            return lifetime.cleanupOperations(.{ &self.second, &self.first });
        }
    };
    var log: Log = .{ .token = .{} };
    var parent: Parent = .{
        .first = .{ .log = &log, .id = 1 },
        .second = .{ .log = &log, .id = 2 },
        .ignored = .{ .log = &log, .id = 9 },
    };
    try t.expect(operation_contract.hasReset(Parent) and lifetime.ResetResult(Parent) == void);
    try t.expect(sender_contract.isSender(lifetime.DeinitResult(Parent)));
    lifetime.resetOperation(&parent);
    var cleanup = lifetime.cleanupOperation(&parent);
    var op: connections.Connection(@TypeOf(cleanup), *Log) = undefined;
    connections.connectInto(&op, &cleanup, &log);
    try t.expectEqual(12, log.events);
    op.start();
    try t.expectEqual(122, log.events);
    log.advance();
    try t.expectEqual(1221, log.events);
    log.advance();
    try t.expectEqual(12215, log.events);
    lifetime.cleanupOperation(&op);
}

test "a plain field never supplies an implicit hook and empty forwarding stays empty" {
    const Plain = struct {
        child: Round.Operation(*Log),
    };
    try t.expect(!operation_contract.hasDeinit(Plain));
    try t.expect(!operation_contract.hasReset(Plain));

    const Chain = @TypeOf(ex.just(.{}).then(struct {
        fn noop() void {}
    }.noop, .{}));
    const Op = operation_contract.OperationOf(Chain, *Log);
    try t.expect(!operation_contract.hasDeinit(Op));
    try t.expect(!operation_contract.hasReset(Op));
    const Child = operation_contract.ChildOf(Chain, *Log);
    try t.expect(!operation_contract.hasReset(Child));
    try t.expect(!operation_contract.hasDeinit(Child));
    if (comptime !@import("builtin").optimize.runtimeSafety()) try t.expectEqual(Op, Child);
    const Group = @TypeOf(ex.whenAll(.{ ex.just(.{}), ex.just(.{}) }));
    const Conn = connections.Connection(Group, *Log);
    try t.expect(!operation_contract.hasDeinit(Conn));
    try t.expect(!operation_contract.hasReset(Conn));
    try t.expect(lifetime.DeinitResult(Conn) == void);
    try t.expect(operation_contract.hasReset(operation_contract.OperationOf(Group, *Log)));
}
