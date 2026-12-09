//! Structured-concurrency scope driver: close admission after the producer ends,
//! cancel children on producer failure/stop or outer cancellation, and join the scope.
const std = @import("std");
const c = @import("../execution/protocol.zig");
const Connection = @import("../execution/connect.zig").Connection;
const fluent = @import("../execution/sender.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const CountingScope = @import("counting_scope.zig");
const Empty = @Tuple(&.{});

fn ScopeRun(comptime S: type) type {
    const Wrapped = CountingScope.Token.Wrap(S);
    return struct {
        scope: *CountingScope,
        producer: S,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                scope: *CountingScope,
                receiver: c.TypedReceiver(Empty, R),
                child: Connection(Wrapped, *Op) = undefined,
                join_op: c.OperationOf(CountingScope.Join, JoinReceiver) = undefined,
                result: c.Completion(Empty) = undefined,
                canceled: std.atomic.Value(bool) = .init(false),
                callback: c.StopCallbackFor(R) = .{},
                started: StartGuard = .{},
                const Op = @This();
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    c.cleanupOperations(.{ &self.join_op, &self.child }, continuation);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.callback.init(self.receiver.getEnv().stop_token, self, cancel);
                    self.child.start();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, _: *const Empty) void {
                    self.result = .{ .value = .{} };
                    self.producerDone();
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.result = .{ .err = err };
                    self.producerDone();
                }
                pub fn setStopped(self: *Op) void {
                    self.result = .stopped;
                    self.producerDone();
                }
                fn producerDone(self: *Op) void {
                    // Producer is retired: it can no longer publish new children.
                    self.scope.close();
                    if (self.result != .value) _ = self.scope.requestStop();
                    self.join_op.start();
                }
                fn cancel(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    self.canceled.store(true, .release);
                    _ = self.scope.requestStop();
                }
                const JoinReceiver = struct {
                    op: *Op,
                    // Cancellation cannot bypass cleanup or mask producer error.
                    pub fn getEnv(self: @This()) c.UnstoppableEnv {
                        return self.op.receiver.getEnv().withStopToken(c.NeverStopToken{});
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
                        self.op.finish(null, false);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.op.finish(err, false);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.finish(null, true);
                    }
                };
                fn finish(self: *Op, err: ?anyerror, stopped: bool) void {
                    self.callback.deinit();
                    const receiver = self.receiver;
                    if (self.result == .err)
                        receiver.setError(self.result.err)
                    else if (err) |e|
                        receiver.setError(e)
                    else if (self.result == .stopped or stopped or self.canceled.load(.acquire))
                        receiver.setStopped()
                    else
                        receiver.setValue(&.{});
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .scope = self.scope, .receiver = .init(receiver) };
            c.connectInto(&out.child, self.scope.getToken().wrap(self.producer), out);
            self.scope.join().connectInto(&out.join_op, Operation(@TypeOf(receiver)).JoinReceiver{ .op = out });
        }
    };
}

pub fn Running(comptime Producer: type) type {
    return fluent.Sender(ScopeRun(Producer));
}

pub fn run(scope: *CountingScope, producer: anytype) Running(@TypeOf(producer)) {
    return fluent.asSender(ScopeRun(@TypeOf(producer)){ .scope = scope, .producer = producer });
}

const ex = @import("../root.zig");
const t = std.testing;
const alloc_env: ex.Env = .{ .allocator = t.allocator };
const inline_scheduler: ex.InlineScheduler = .{};
const IgnoreError = struct {
    pub fn call(_: @This(), err: anyerror) void {
        std.debug.panic("unexpected error {s}", .{@errorName(err)});
    }
};
const Capture = struct {
    token: ex.StopToken = .{},
    finished: bool = false,
    stopped: bool = false,
    pub fn getEnv(self: *@This()) ex.Env {
        return .{ .stop_token = self.token, .start_scheduler = ex.StartScheduler.init(&inline_scheduler) };
    }
    pub fn setValue(self: *@This(), _: *const Empty) void {
        self.finished = true;
    }
    pub fn setStopped(self: *@This()) void {
        self.finished = true;
        self.stopped = true;
    }
    pub fn setError(_: *@This(), err: anyerror) void {
        std.debug.panic("unexpected error {s}", .{@errorName(err)});
    }
};

test "scope driver producer errors cancel children drain and report original error" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate = try ex.sync.Semaphore.init(0, 1);
    try ex.spawn(gate.acquire().uponError(IgnoreError, .{}), scope.getToken(), alloc_env);
    try t.expectError(error.AcceptFailed, run(&scope, ex.justError(Empty, error.AcceptFailed)).syncWait(.{}));
}

test "scope driver outer cancellation cancels producer and children then drains" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    var gate = try ex.sync.Semaphore.init(0, 1);
    try ex.spawn(gate.acquire().uponError(IgnoreError, .{}), scope.getToken(), alloc_env);
    var capture: Capture = .{ .token = stop.token() };
    var operation: ex.Connection(@TypeOf(run(&scope, gate.acquire())), @TypeOf(&capture)) = undefined;
    ex.connectInto(&operation, run(&scope, gate.acquire()), &capture);
    operation.start();
    _ = stop.requestStop();
    try t.expect(capture.finished and capture.stopped);
}

test "scope driver successful producer drains without canceling children" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate = try ex.sync.Semaphore.init(0, 1);
    try ex.spawn(gate.acquire().uponError(IgnoreError, .{}), scope.getToken(), alloc_env);
    var capture: Capture = .{};
    var operation: ex.Connection(@TypeOf(run(&scope, ex.just(.{}))), @TypeOf(&capture)) = undefined;
    ex.connectInto(&operation, run(&scope, ex.just(.{})), &capture);
    operation.start();
    try t.expect(!capture.finished);
    try t.expect(!scope.stop.token().stopRequested());
    try gate.release();
    try t.expect(capture.finished and !capture.stopped);
}

test "scope driver pre-cancellation and cancellation after producer retirement" {
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate = try ex.sync.Semaphore.init(0, 1);
    try ex.spawn(gate.acquire().uponError(IgnoreError, .{}), scope.getToken(), alloc_env);
    var capture: Capture = .{ .token = stop.token() };
    var operation: ex.Connection(@TypeOf(run(&scope, ex.just(.{}))), @TypeOf(&capture)) = undefined;
    ex.connectInto(&operation, run(&scope, ex.just(.{})), &capture);
    operation.start();
    try t.expect(!capture.finished);
    _ = stop.requestStop();
    try t.expect(capture.finished and capture.stopped);
    var other: ex.CountingScope = .{};
    defer other.deinit();
    try t.expectEqual(null, try run(&other, gate.acquire()).syncWait(.{ .stop_token = stop.token() }));
}
