const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const fluent = ex.execution.sender;
const support = @import("support.zig");
const t = std.testing;
const Channel = enum { value, err, stopped };

// The receiver itself is in the allocation it destroys. Merely caching a
// receiver pointer before signaling is not sufficient to pass this test.
fn destroyOnCompletion(input: anytype, comptime expected: Channel) !void {
    var sender = input;
    const S = @TypeOf(sender);
    const Signal = struct {
        done: support.Event = .{},
        channel: Channel = undefined,
    };
    const Node = struct {
        operation: connections.Connection(S, *@This()) = undefined,
        signal: *Signal,
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{ .allocator = t.allocator };
        }
        fn finish(self: *@This(), channel: Channel) void {
            const signal = self.signal;
            signal.channel = channel;
            ex.execution.cleanup.cleanupOperation(&self.operation);
            t.allocator.destroy(self);
            signal.done.set();
        }
        pub fn setValue(self: *@This(), result: anyerror!S.Values) void {
            _ = result catch return self.finish(.err);
            self.finish(.value);
        }
        pub fn setStopped(self: *@This()) void {
            self.finish(.stopped);
        }
    };
    var signal: Signal = .{};
    const node = try t.allocator.create(Node);
    node.* = .{ .signal = &signal };
    connections.connectInto(&node.operation, &sender, node);
    node.operation.start();
    signal.done.wait();
    try t.expectEqual(expected, signal.channel);
}

test "all completion channels may destroy both connection and receiver inline" {
    try destroyOnCompletion(ex.just(true).repeatUntil(), .value);
    try destroyOnCompletion(ex.justError(ex.Values(.{bool}), error.Failed).repeatUntil(), .err);
    try destroyOnCompletion(ex.justStopped(ex.Values(.{bool})).repeatUntil(), .stopped);
    try destroyOnCompletion(ex.just(42).continuesOn(ex.InlineScheduler{}), .value);
    try destroyOnCompletion(ex.whenAll(.{ ex.just(1), ex.just(2) }), .value);
    try destroyOnCompletion(ex.whenAny(.{ ex.just(1), ex.just(2) }), .value);
    var backend: @import("io.zig").Backend = .{};
    try destroyOnCompletion(ex.io.writeSome(&backend, 1, "hello", 0), .value);
}

test "asynchronous forwarding may destroy an embedded receiver" {
    const pool = try ex.ThreadPool.init(t.allocator, 2);
    defer pool.deinit();
    try destroyOnCompletion(ex.just(true).startsOn(pool.getScheduler()).repeatUntil(), .value);
    try destroyOnCompletion(ex.just(42).continuesOn(pool.getScheduler()), .value);
    try destroyOnCompletion(ex.whenAll(.{
        ex.just(1).startsOn(pool.getScheduler()),
        ex.just(2).startsOn(pool.getScheduler()),
    }), .value);
    var shared = try ex.just(42).startsOn(pool.getScheduler()).split(t.allocator);
    defer shared.deinit();
    try destroyOnCompletion(shared.sender(), .value);
}

test "another thread may complete and destroy an operation before start returns" {
    const Source = struct {
        pub const Values = ex.Values(.{});
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                pub fn start(self: *@This()) void {
                    const worker = std.Thread.spawn(.{}, run, .{self}) catch |err|
                        return self.receiver.setValue(err);
                    // Only this local handle is accessed after publication.
                    worker.join();
                }
                fn run(self: *@This()) void {
                    self.receiver.setValue(.{});
                }
            };
        }
        pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
        }
    };
    try destroyOnCompletion(fluent.asSender(Source{}), .value);
}

test "typed never-stop environment eliminates I/O callback storage through adaptors" {
    const Static = struct {
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{usize})) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    const Dynamic = struct {
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{usize})) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    var backend: @import("io.zig").Backend = .{};
    var sender = ex.io.writeSome(&backend, 1, "abc", 0).continuesOn(ex.InlineScheduler{});
    const A = @TypeOf(sender).Operation(*Static);
    const B = @TypeOf(sender).Operation(*Dynamic);
    try t.expectEqual(0, @sizeOf(receivers.StopCallbackFor(*Static)));
    try t.expect(@sizeOf(B) >= @sizeOf(A) + @sizeOf(tokens.StopCallback));
    var receiver: Static = .{};
    var operation: connections.Connection(@TypeOf(sender), *Static) = undefined;
    connections.connectInto(&operation, &sender, &receiver);
    operation.start();
    try t.expectEqual(1, backend.calls);
}

test "literal stop tokens keep environment convenience compatible" {
    const env: environment.Env = .{};
    const dynamic = env.withStopToken(.{});
    try t.expectEqual(environment.Env, @TypeOf(dynamic));
    try t.expect(!dynamic.stop_token.stopPossible());
    const static = env.withStopToken(tokens.NeverStopToken{});
    try t.expectEqual(environment.UnstoppableEnv, @TypeOf(static));
    try t.expectEqual(42, (try ex.just(42).syncWait(.{ .stop_token = .{} })).?[0]);
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expectEqual(null, try ex.schedule(ex.InlineScheduler{}).syncWait(.{ .stop_token = .{ .source = &stop } }));
}

const Checked = struct {
    pub const Values = ex.Values(.{i32});
    pub const Result = error{Invalid}!Values;
    mode: Channel,

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: receivers.Receiver(Values, R),
            mode: Channel,

            pub fn start(self: *@This()) void {
                const result: Result = switch (self.mode) {
                    .value => .{42},
                    .err => error.Invalid,
                    .stopped => return self.receiver.setStopped(),
                };
                self.receiver.setValue(result);
            }
        };
    }
    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver), .mode = self.mode };
    }
};

test "a generic receiver gets the success tuple and the exact error set by value" {
    const Capture = struct {
        number: i32 = 0,
        failed: bool = false,
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anytype) void {
            const Result = @TypeOf(result);
            comptime std.safety.assert(Result == error{}!Checked.Values or Result == Checked.Result);
            if (result) |values| {
                self.number = values[0];
            } else |err| {
                self.failed = err == error.Invalid;
            }
        }
    };
    var capture: Capture = .{};
    const receiver = receivers.Receiver(Checked.Values, *Capture).init(&capture);
    receiver.setValue(.{42});
    try t.expectEqual(42, capture.number);
    const success: Checked.Result = .{43};
    receiver.setValue(success);
    try t.expectEqual(43, capture.number);
    receiver.setValue(error.Invalid);
    try t.expect(capture.failed);
}

test "one typed error union reaches the receiver through inline and queued delivery" {
    const Receiver = struct {
        count: usize = 0,
        outcome: ?Channel = null,
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        pub fn setValue(self: *@This(), result: error{ Invalid, SchedulerStopped }!Checked.Values) void {
            self.count += 1;
            const values = result catch |err| {
                std.safety.assert(err == error.Invalid);
                self.outcome = .err;
                return;
            };
            std.safety.assert(values[0] == 42);
            self.outcome = .value;
        }
        pub fn setStopped(self: *@This()) void {
            self.count += 1;
            self.outcome = .stopped;
        }
    };
    for ([_]Channel{ .value, .err, .stopped }) |mode| {
        var loop: ex.RunLoop = .{};
        inline for (.{ ex.InlineScheduler{}, loop.getScheduler() }) |scheduler| {
            var work = fluent.asSender(Checked{ .mode = mode }).continuesOn(scheduler).retire();
            var receiver: Receiver = .{};
            var op: connections.Connection(@TypeOf(work), *Receiver) = undefined;
            connections.connectInto(&op, &work, &receiver);
            op.start();
            if (@TypeOf(scheduler) == ex.RunLoop.Scheduler) {
                try t.expectEqual(0, receiver.count);
                loop.finish();
                loop.run();
            }
            try t.expectEqual(1, receiver.count);
            try t.expectEqual(mode, receiver.outcome.?);
            ex.execution.cleanup.cleanupOperation(&op);
        }
    }
}
