//! TCP service shutdown: close admission after accept ends, cancel on failure, and join every session.
const std = @import("std");
const ex = @import("../root.zig");
const Empty = ex.Values(.{});

fn AcceptLoop(comptime S: type) type {
    const Wrapped = ex.WithStopToken(S);
    return struct {
        scope: *ex.CountingScope,
        producer: S,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                scope: *ex.CountingScope,
                receiver: ex.TypedReceiver(Empty, R),
                child: ex.Connection(Wrapped, *Op) = undefined,
                join_op: ex.meta.OperationOf(ex.CountingScope.Join, JoinReceiver) = undefined,
                result: ex.Completion(Empty) = undefined,
                canceled: std.atomic.Value(bool) = .init(false),
                callback: ex.StopCallbackFor(R) = .{},
                output: Empty = .{},
                const Op = @This();
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    ex.cleanupOperations(.{ &self.join_op, &self.child }, continuation);
                }
                pub fn start(self: *Op) void {
                    self.callback.init(self.receiver.getEnv().stop_token, self, cancel);
                    self.child.start();
                }
                pub fn getEnv(self: *Op) ex.EnvOf(R) {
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
                    pub fn getEnv(self: @This()) ex.UnstoppableEnv {
                        return self.op.receiver.getEnv().withStopToken(ex.NeverStopToken{});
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
                    if (self.result == .err) receiver.setError(self.result.err) else if (err) |e| receiver.setError(e) else if (self.result == .stopped or stopped or self.canceled.load(.acquire)) receiver.setStopped() else receiver.setValue(&self.output);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .scope = self.scope, .receiver = .init(receiver) };
            ex.connectInto(&out.child, self.scope.getToken().wrap(self.producer), out);
            self.scope.join().connectInto(&out.join_op, Operation(@TypeOf(receiver)).JoinReceiver{ .op = out });
        }
    };
}
pub fn Running(comptime Producer: type) type {
    return ex.Sender(AcceptLoop(Producer));
}

pub fn run(scope: *ex.CountingScope, producer: anytype) Running(@TypeOf(producer)) {
    return ex.asSender(AcceptLoop(@TypeOf(producer)){ .scope = scope, .producer = producer });
}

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

test "service lifetime producer errors cancel children drain and report original error" {
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    var gate = try ex.sync.Semaphore.init(0, 1);
    try ex.spawn(gate.acquire().uponError(IgnoreError, .{}), scope.getToken(), alloc_env);
    try t.expectError(error.AcceptFailed, run(&scope, ex.justError(Empty, error.AcceptFailed)).syncWait(.{}));
}

test "service lifetime outer cancellation cancels producer and children then drains" {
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

test "service lifetime successful producer drains without canceling children" {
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

test "service lifetime pre-cancellation and cancellation after producer retirement" {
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
