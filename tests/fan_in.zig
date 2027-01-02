const std = @import("std");
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const environment = ex.protocol.environment;
const operation_contract = ex.protocol.operation;
const tokens = ex.protocol.stop_token;
const lifetime = ex.execution.cleanup;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const t = std.testing;
const Empty = @Tuple(&.{});

const Gate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release_worker: std.atomic.Value(bool) = .init(false),
    callback: tokens.StopCallback = .{},
    target: *anyopaque = undefined,
    send: *const fn (*anyopaque, ?anyerror) void = undefined,
    origin: std.Thread.Id = undefined,

    fn pause(ctx: *anyopaque) void {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        // Only use the external gate after detaching. requestStop is still on the stack.
        self.callback.deinit();
        self.entered.store(true, .release);
        while (!self.release_worker.load(.acquire)) std.atomic.spinLoopHint();
    }
    fn finish(self: *Gate, err: ?anyerror) void {
        std.safety.assert(self.origin == std.Thread.getCurrentId());
        self.send(self.target, err);
    }
};

const Later = struct {
    gate: *Gate,
    pause_stop: bool = false,
    pub const Values = Empty;
    pub const CompletionBehavior = struct {
        pub const timing: behavior.Timing = .deferred;
        pub const affinity: behavior.Affinity = .same_thread;
    };
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: receivers.Receiver(Values, R),
            pending: Later,
            pub fn start(self: *@This()) void {
                const gate = self.pending.gate;
                gate.target = self;
                gate.send = complete;
                gate.origin = std.Thread.getCurrentId();
                if (self.pending.pause_stop)
                    gate.callback.init(self.receiver.getEnv().toDynamic().stop_token, gate, Gate.pause);
            }
            fn complete(ctx: *anyopaque, err: ?anyerror) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (err) |e| return self.receiver.setValue(e);
                self.receiver.setValue(.{});
            }
        };
    }
    pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
        out.* = .{ .pending = self, .receiver = .init(r) };
    }
};

fn Capture(comptime E: type) type {
    return struct {
        env: E = .{},
        delivered: ?std.Thread.Id = null,
        err: ?anyerror = null,
        pub fn getEnv(self: *@This()) E {
            return self.env;
        }
        pub fn setValue(self: *@This(), result: anyerror!Empty) void {
            std.safety.assert(self.delivered == null);
            self.delivered = std.Thread.getCurrentId();
            _ = result catch |e| {
                self.err = e;
            };
        }
        pub fn setStopped(_: *@This()) void {
            @panic("unexpected stop");
        }
    };
}

fn stopInWorker(source: *tokens.StopSource, id: *std.Thread.Id) void {
    id.* = std.Thread.getCurrentId();
    _ = source.requestStop();
}

test "two same-thread children can deliver whenAll on the parent cancellation thread" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var a: Gate = .{};
    var b: Gate = .{};
    var work = ex.whenAll(.{ Later{ .gate = &a, .pause_stop = true }, Later{ .gate = &b } });
    var r = Capture(environment.Env){ .env = .{ .stop_token = source.token() } };
    var op: connections.Connection(@TypeOf(work), *@TypeOf(r)) = undefined;
    try t.expect(@FieldType(@TypeOf(op.child), "claimed") == void);
    try t.expect(@TypeOf(op.child.bridge.remaining) == std.atomic.Value(usize));
    connections.connectInto(&op, &work, &r);
    defer lifetime.cleanupOperation(&op);
    op.start();
    var other: std.Thread.Id = undefined;
    const thread = try std.Thread.spawn(.{}, stopInWorker, .{ &source, &other });
    while (!a.entered.load(.acquire)) std.atomic.spinLoopHint();
    b.finish(error.ObservedFirst);
    a.finish(error.ObservedSecond);
    const was_pending = r.delivered == null;
    a.release_worker.store(true, .release);
    thread.join();
    try t.expect(was_pending);
    try t.expect(other != std.Thread.getCurrentId());
    try t.expectEqual(other, r.delivered.?);
    try t.expectEqual(error.ObservedFirst, r.err.?);
}

test "without parent cancellation a later same-thread failure wins in observation order" {
    var a: Gate = .{};
    var b: Gate = .{};
    var work = ex.whenAll(.{ Later{ .gate = &a }, ex.just(.{}), Later{ .gate = &b } });
    var r: Capture(environment.UnstoppableEnv) = .{};
    var op: connections.Connection(@TypeOf(work), *@TypeOf(r)) = undefined;
    try t.expect(@TypeOf(op.child.bridge.remaining) == usize);
    try t.expectEqual(.same_thread, behavior.affinity(@TypeOf(work), environment.UnstoppableEnv));
    connections.connectInto(&op, &work, &r);
    defer lifetime.cleanupOperation(&op);
    op.start();
    try t.expect(r.delivered == null);
    b.finish(error.ObservedFirst);
    try t.expect(r.delivered == null);
    a.finish(error.ObservedSecond);
    try t.expectEqual(std.Thread.getCurrentId(), r.delivered.?);
    try t.expectEqual(error.ObservedFirst, r.err.?);
}

test "a sole error source may fail or succeed on successive whenAll starts" {
    var gate: Gate = .{};
    var work = ex.whenAll(.{ ex.just(.{}), Later{ .gate = &gate } });
    var r: Capture(environment.UnstoppableEnv) = .{};
    var op: operation_contract.OperationOf(@TypeOf(work), *@TypeOf(r)) = undefined;
    try t.expect(@TypeOf(op.claimed) == void);
    work.connectInto(&op, &r);
    defer lifetime.cleanupOperation(&op);
    for ([_]?anyerror{ error.First, null, error.Last }, 0..) |err, i| {
        if (i != 0) lifetime.resetOperation(&op);
        r = .{};
        op.start();
        try t.expect(r.delivered == null);
        gate.finish(err);
        try t.expectEqual(std.Thread.getCurrentId(), r.delivered.?);
        try t.expectEqual(err, r.err);
    }
}

test "whenAny stores its first failure before requesting cancellation" {
    var a: Gate = .{};
    var b: Gate = .{};
    var work = ex.whenAny(.{ Later{ .gate = &a }, Later{ .gate = &b } });
    var r: Capture(environment.UnstoppableEnv) = .{};
    var op: connections.Connection(@TypeOf(work), *@TypeOf(r)) = undefined;
    try t.expect(@TypeOf(op.child.bridge.remaining) == usize);
    try t.expectEqual(.same_thread, behavior.affinity(@TypeOf(work), environment.UnstoppableEnv));
    connections.connectInto(&op, &work, &r);
    defer lifetime.cleanupOperation(&op);
    op.start();
    b.finish(error.ObservedFirst);
    try t.expect(r.delivered == null);
    a.finish(null);
    try t.expectEqual(std.Thread.getCurrentId(), r.delivered.?);
    try t.expectEqual(error.ObservedFirst, r.err.?);
}

test "a joined worker may race an earlier same-thread branch" {
    const Joining = struct {
        gate: *Gate,
        pub const Values = Empty;
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .synchronous;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                r: receivers.Receiver(Values, R),
                gate: *Gate,
                fn worker(self: *@This()) void {
                    const gate = self.gate;
                    gate.entered.store(true, .release);
                    while (!gate.release_worker.load(.acquire)) std.atomic.spinLoopHint();
                    self.r.setValue(error.Worker);
                }
                pub fn start(self: *@This()) void {
                    const gate = self.gate;
                    const thread = std.Thread.spawn(.{}, worker, .{self}) catch @panic("thread spawn failed");
                    while (!gate.entered.load(.acquire)) std.atomic.spinLoopHint();
                    gate.release_worker.store(true, .release);
                    gate.finish(error.Caller);
                    thread.join();
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
            out.* = .{ .gate = self.gate, .r = .init(r) };
        }
    };
    for (0..64) |_| {
        var gate: Gate = .{};
        var work = ex.whenAll(.{ Later{ .gate = &gate }, Joining{ .gate = &gate } });
        var r: Capture(environment.UnstoppableEnv) = .{};
        var op: connections.Connection(@TypeOf(work), *@TypeOf(r)) = undefined;
        // White-box check. With this branch order the plain claim is unsafe.
        try t.expect(@FieldType(@TypeOf(op.child), "claimed") == std.atomic.Value(bool));
        try t.expect(@TypeOf(op.child.bridge.remaining) == usize);
        connections.connectInto(&op, &work, &r);
        defer lifetime.cleanupOperation(&op);
        op.start();
        try t.expectEqual(std.Thread.getCurrentId(), r.delivered.?);
        try t.expect(r.err.? == error.Caller or r.err.? == error.Worker);
    }
}

test "empty whenAll clears a shared stop flag on reset and still prioritizes errors" {
    const Branch = struct {
        pub const Values = Empty;
        pub const CompletionBehavior = struct {
            pub const timing = .synchronous;
            pub const affinity = .same_thread;
            pub const err = .never;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                first: bool = true,
                pub fn start(self: *@This()) void {
                    if (!self.first) return self.receiver.setValue(.{});
                    self.first = false;
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(_: @This(), out: anytype, r: anytype) void {
            out.* = .{ .receiver = .init(r) };
        }
    };
    const Receiver = struct {
        done: ?bool = null,
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            return .{};
        }
        pub fn setStopped(self: *@This()) void {
            self.done = false;
        }
        pub fn setValue(self: *@This(), result: error{}!Empty) void {
            _ = result catch unreachable;
            self.done = true;
        }
    };
    var work = ex.whenAll(.{ Branch{}, ex.just(.{}) });
    var r: Receiver = .{};
    var op: operation_contract.OperationOf(@TypeOf(work), *Receiver) = undefined;
    try t.expect(@TypeOf(op.results) == void);
    work.connectInto(&op, &r);
    defer lifetime.cleanupOperation(&op);
    op.start();
    try t.expectEqual(false, r.done.?);
    lifetime.resetOperation(&op);
    op.start();
    try t.expectEqual(true, r.done.?);
    const failed = ex.whenAll(.{ Branch{}, ex.justError(Empty, error.TestFailure) });
    try t.expectError(error.TestFailure, failed.syncWait(.{}));
}
