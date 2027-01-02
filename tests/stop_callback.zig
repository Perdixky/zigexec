const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const fluent = ex.execution.sender;
const t = std.testing;
const Event = @import("support.zig").Event;
const AwaitStop = @import("support.zig").AwaitStop;
fn increment(ctx: *anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(ctx));
    count.* += 1;
}

test "callbacks invoke once; late registration invokes immediately; null token never invokes" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var calls: usize = 0;
    var first: tokens.StopCallback = .{};
    first.init(source.token(), &calls, increment);
    defer first.deinit();
    try t.expect(source.requestStop());
    try t.expect(!source.requestStop());
    var late: tokens.StopCallback = .{};
    late.init(source.token(), &calls, increment);
    defer late.deinit();
    var never: tokens.StopCallback = .{};
    never.init(.{}, &calls, increment);
    never.deinit();
    try t.expectEqual(2, calls);
}

test "unregistering prevents invocation, including removing another callback during dispatch" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var calls: usize = 0;
    var removed: tokens.StopCallback = .{};
    removed.init(source.token(), &calls, increment);
    removed.deinit();
    var earlier: tokens.StopCallback = .{};
    earlier.init(source.token(), &calls, increment);
    const Remove = struct {
        fn call(ctx: *anyopaque) void {
            const callback: *tokens.StopCallback = @ptrCast(@alignCast(ctx));
            callback.deinit();
        }
    };
    var remover: tokens.StopCallback = .{};
    remover.init(source.token(), &earlier, Remove.call);
    defer remover.deinit();
    _ = source.requestStop();
    try t.expectEqual(0, calls);
}

test "registration can destroy itself during dispatch and during immediate registration" {
    const SelfDelete = struct {
        callback: tokens.StopCallback = .{},
        fn invoke(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.callback.deinit();
            t.allocator.destroy(self);
        }
    };
    var source: tokens.StopSource = .{};
    defer source.deinit();
    const first = try t.allocator.create(SelfDelete);
    first.* = .{};
    first.callback.init(source.token(), first, SelfDelete.invoke);
    _ = source.requestStop();
    const second = try t.allocator.create(SelfDelete);
    second.* = .{};
    second.callback.init(source.token(), second, SelfDelete.invoke);
}

test "foreign unregister waits until callback has returned" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    const State = struct {
        entered: Event = .{},
        release: Event = .{},
        completed: std.atomic.Value(bool) = .init(false),
        fn invoke(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.set();
            self.release.wait();
            self.completed.store(true, .release);
        }
        fn request(s: *tokens.StopSource) void {
            _ = s.requestStop();
        }
        fn remove(callback: *tokens.StopCallback, self: *@This(), removing: *Event) void {
            removing.set();
            callback.deinit();
            std.safety.assert(self.completed.load(.acquire));
        }
    };
    var state: State = .{};
    var callback: tokens.StopCallback = .{};
    callback.init(source.token(), &state, State.invoke);
    const requester = try std.Thread.spawn(.{}, State.request, .{&source});
    defer requester.join();
    state.entered.wait();
    var removing: Event = .{};
    const remover = try std.Thread.spawn(.{}, State.remove, .{ &callback, &state, &removing });
    removing.wait();
    state.release.set();
    remover.join();
}

test "registration, removal and stop request races never invoke twice or access freed node" {
    const Race = struct {
        fn request(source: *tokens.StopSource) void {
            _ = source.requestStop();
        }
        fn count(ctx: *anyopaque) void {
            const calls: *std.atomic.Value(usize) = @ptrCast(@alignCast(ctx));
            _ = calls.fetchAdd(1, .monotonic);
        }
    };
    for (0..100) |_| {
        var source: tokens.StopSource = .{};
        var calls = std.atomic.Value(usize).init(0);
        const requester = try std.Thread.spawn(.{}, Race.request, .{&source});
        const callback = try t.allocator.create(tokens.StopCallback);
        callback.* = .{};
        callback.init(source.token(), &calls, Race.count);
        callback.deinit();
        t.allocator.destroy(callback);
        requester.join();
        try t.expect(calls.load(.acquire) <= 1);
        source.deinit();
    }
}

test "callback-driven cancellation propagates through nested graph without polling" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var added: tokens.StopSource = .{};
    defer added.deinit();
    var sender = ex.whenAll(.{
        ex.whenAll(.{ fluent.asSender(AwaitStop{}), ex.just(.{}) }),
        ex.just(.{}),
    }).withStopToken(added.token()).withStopToken(source.token());
    const Receiver = struct {
        const Operation = connections.Connection(@TypeOf(sender), *@This());
        operation: *Operation,
        called: bool = false,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!@TypeOf(sender).Values) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected error");
            };
            defer self.completeOwnership();
            @panic("unexpected value");
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            t.allocator.destroy(self.operation);
            self.called = true;
        }
    };
    const Operation = Receiver.Operation;
    const operation = try t.allocator.create(Operation);
    var receiver: Receiver = .{ .operation = operation };
    connections.connectInto(operation, &sender, &receiver);
    operation.start();
    try t.expect(!receiver.called);
    _ = source.requestStop();
    try t.expect(receiver.called);
}

test "callbacks support recursive requests and registration during dispatch" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    const State = struct {
        source: *tokens.StopSource,
        calls: usize = 0,
        fn nested(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
        fn invoke(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.safety.assert(!self.source.requestStop());
            var callback: tokens.StopCallback = .{};
            callback.init(self.source.token(), self, nested);
            callback.deinit();
            self.calls += 1;
        }
    };
    var state: State = .{ .source = &source };
    var callback: tokens.StopCallback = .{};
    callback.init(source.token(), &state, State.invoke);
    defer callback.deinit();
    _ = source.requestStop();
    try t.expectEqual(2, state.calls);
}

test "withStopToken resolves effective stop token before connecting child sender" {
    const CaptureAtConnect = struct {
        pub const Values = ex.Values(.{});
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: ex.execution.receiver.Receiver(Values, R),
                cached_token: tokens.StopToken = .{},
                callback: tokens.StopCallback = .{},
                pub fn start(self: *@This()) void {
                    if (self.cached_token.stopRequested()) return self.receiver.setStopped();
                    self.callback.init(self.cached_token, self, onStop);
                }
                fn onStop(ctx: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.callback.deinit();
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            // Read getEnv().stop_token during connectInto (before start).
            out.cached_token = out.receiver.getEnv().toDynamic().stop_token;
        }
    };
    var outer: tokens.StopSource = .{};
    defer outer.deinit();
    var added: tokens.StopSource = .{};
    defer added.deinit();
    const Receiver = struct {
        token: tokens.StopToken,
        stopped: bool = false,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(_: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch @panic("unexpected error");
            @panic("unexpected value");
        }
        pub fn setStopped(self: *@This()) void {
            self.stopped = true;
        }
    };
    var sender = fluent.asSender(CaptureAtConnect{}).withStopToken(added.token());
    var receiver: Receiver = .{ .token = outer.token() };
    var op: connections.Connection(@TypeOf(sender), *Receiver) = undefined;
    connections.connectInto(&op, &sender, &receiver);
    op.start();
    try t.expect(!receiver.stopped);
    // Requesting stop on the OUTER token must reach the token captured at connectInto.
    _ = outer.requestStop();
    try t.expect(receiver.stopped);
}
