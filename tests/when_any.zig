const std = @import("std");
const ex = @import("zigexec");
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const t = std.testing;
const support = @import("support.zig");
const Empty = ex.Values(.{});

test "whenAll passes separate arguments and normal then tuple return stays one value" {
    const Add = struct {
        pub fn call(_: @This(), left: i64, flag: bool, right: i64) i64 {
            return left + @as(i64, @intFromBool(flag)) + right;
        }
    };
    const task = ex.whenAll(.{ ex.just(.{ 41, true }), ex.just(.{0}) });
    try t.expectEqual(42, (try task.then(Add, .{}).syncWait(.{})).?[0]);
    const Pair = struct {
        pub fn call(_: @This()) ex.Values(.{ i64, bool }) {
            return .{ 41, true };
        }
    };
    try t.expectEqual(ex.Values(.{ex.Values(.{ i64, bool })}), @TypeOf(ex.just(.{}).then(Pair, .{})).Values);
    try t.expectEqual(Empty, @TypeOf(ex.whenAll(.{ ex.just(.{}), ex.just(.{}) })).Values);
}

test "whenAny returns a named tagged union of each branch completion tuple" {
    const task = ex.whenAny(.{ .number = ex.just(.{42}), .text = ex.just(.{@as([]const u8, "hi")}) });
    const Read = struct {
        pub fn call(_: @This(), result: ex.protocol.sender.ValueOf(@TypeOf(task))) i64 {
            return switch (result) {
                .number => |values| values[0],
                .text => |values| @intCast(values[0].len),
            };
        }
    };
    try t.expectEqual(42, (try task.then(Read, .{}).syncWait(.{})).?[0]);
    const indexed = (try ex.whenAny(.{ ex.just(.{}), ex.just(.{42}) }).syncWait(.{})).?[0];
    try t.expectEqualStrings("0", @tagName(indexed));
    try t.expectEqual(Empty, @TypeOf(indexed.@"0"));
}

test "whenAny starts every branch cancels losers and first error or stopped wins" {
    const task = ex.whenAny(.{ .pending = support.AwaitStop{}, .winner = ex.just(.{ true, @as(u8, 7) }) });
    const result = (try task.syncWait(.{})).?[0];
    try t.expect(result == .winner);
    try t.expect(result.winner[0]);
    try t.expectEqual(7, result.winner[1]);
    try t.expectError(error.First, ex.whenAny(.{ ex.justError(Empty, error.First), ex.just(.{42}) }).syncWait(.{}));
    try t.expect((try ex.whenAny(.{ ex.justStopped(Empty), ex.justError(Empty, error.Later) }).syncWait(.{})) == null);
    // A losing error does not replace the winner.
    const won = (try ex.whenAny(.{ .ok = ex.just(.{42}), .err = ex.justError(Empty, error.Later) }).syncWait(.{})).?[0];
    try t.expectEqual(42, won.ok[0]);
}

test "whenAny external cancellation drains all pending branches" {
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expect((try ex.whenAny(.{ support.AwaitStop{}, support.AwaitStop{} }).syncWait(.{ .stop_token = stop.token() })) == null);
}

test "whenAny skips starts on prior stop and honours stop while draining a winner" {
    const Mark = struct {
        calls: *usize,
        stop: *tokens.StopSource,
        pub fn call(self: @This()) void {
            self.calls.* += 1;
            _ = self.stop.requestStop();
        }
    };
    inline for (.{ true, false }) |pre_stopped| {
        var stop: tokens.StopSource = .{};
        defer stop.deinit();
        if (pre_stopped) _ = stop.requestStop();
        var calls: usize = 0;
        const cancel = ex.just(.{}).then(Mark, .{ &calls, &stop });
        const race = ex.whenAny(.{ ex.just(.{}), cancel });
        try t.expectEqual(Empty, @TypeOf(race).Values);
        try t.expectEqual(null, try race.syncWait(.{ .stop_token = stop.token() }));
        try t.expectEqual(@as(usize, if (pre_stopped) 0 else 1), calls);
    }
}

test "whenAny coalesces duplicate success signatures" {
    const race = ex.whenAny(.{ .text = ex.just(true), .first = ex.just(41), .second = ex.just(42) });
    const Result = @FieldType(@TypeOf(race).Values, "0");
    try t.expectEqual(2, @typeInfo(Result).@"union".field_names.len);
    try t.expect(!@hasField(Result, "second"));
    try t.expect((try race.syncWait(.{})).?[0].text[0]);
    const never = ex.execution.sender.asSender(support.AwaitStop{}).letValue(ex.just(0), .{});
    const later = ex.whenAny(.{ .pending = support.AwaitStop{}, .first = never, .second = ex.just(42) });
    try t.expectEqual(42, (try later.syncWait(.{})).?[0].first[0]);
}

test "whenAny observes loser cleanup performed before completion" {
    const Late = struct {
        exited: *bool,
        pub const Values = Empty;
        pub fn Operation(comptime R: type) type {
            return struct {
                exited: *bool,
                receiver: receivers.Receiver(Empty, R),
                output: Empty = .{},
                pub fn start(self: *@This()) void {
                    self.exited.* = true;
                    self.receiver.setValue(self.output);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .exited = self.exited, .receiver = .init(receiver) };
        }
    };
    const Check = struct {
        exited: *bool,
        pub fn call(self: @This(), _: anytype) !void {
            try t.expect(self.exited.*);
        }
    };
    var exited = false;
    _ = try ex.whenAny(.{ ex.just(.{42}), Late{ .exited = &exited } }).then(Check, .{&exited}).syncWait(.{});
}

test "whenAny races parallel completions without changing winning payload" {
    const pool = try ex.ThreadPool.init(t.allocator, 4);
    defer pool.deinit();
    const scheduler = pool.getScheduler();
    for (0..100) |_| {
        const result = (try ex.whenAny(.{
            .left = ex.just(.{@as(i64, 123)}).startsOn(scheduler),
            .right = ex.just(.{ @as(u8, 7), true }).startsOn(scheduler),
        }).syncWait(.{})).?[0];
        switch (result) {
            .left => |values| try t.expectEqual(123, values[0]),
            .right => |values| {
                try t.expectEqual(7, values[0]);
                try t.expect(values[1]);
            },
        }
    }
}

test "whenAny waits for all source completions and permits root destruction" {
    const Source = struct {
        const Self = @This();
        published: *support.Event,
        proceed: *support.Event,
        pub const Values = ex.Values(.{i64});
        pub fn Operation(comptime R: type) type {
            return struct {
                source: Self,
                receiver: receivers.Receiver(Values, R),
                output: Values = .{42},
                pub fn start(self: *@This()) void {
                    const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
                        self.receiver.setValue(err);
                        return;
                    };
                    thread.detach();
                }
                fn run(self: *@This()) void {
                    self.source.published.set();
                    self.source.proceed.wait();
                    std.safety.assert(self.output[0] == 42);
                    self.receiver.setValue(self.output);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .source = self, .receiver = .init(receiver) };
        }
    };
    var published: support.Event = .{};
    var proceed: support.Event = .{};
    var task = ex.whenAny(.{
        .source = Source{ .published = &published, .proceed = &proceed },
        .pending = support.AwaitStop{},
    });
    const Capture = struct {
        const Op = connections.Connection(@TypeOf(task), *@This());
        op: *Op,
        called: std.atomic.Value(bool) = .init(false),
        done: support.Event = .{},
        pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!@TypeOf(task).Values) void {
            const value = result catch {
                defer self.completeOwnership();
                @panic("unexpected error");
            };
            defer self.completeOwnership();
            std.safety.assert(value[0].source[0] == 42);
            self.called.store(true, .release);
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stop");
        }
        fn completeOwnership(self: *@This()) void {
            t.allocator.destroy(self.op);
            self.done.set();
        }
    };
    const Op = Capture.Op;
    const op = try t.allocator.create(Op);
    var capture: Capture = .{ .op = op };
    connections.connectInto(op, &task, &capture);
    op.start();
    published.wait();
    const early = capture.called.load(.acquire);
    proceed.set();
    capture.done.wait();
    try t.expect(!early);
    try t.expect(capture.called.load(.acquire));
}

test "whenAny forwards mid-flight external cancellation and drains registrations" {
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var entered: [2]support.Event = .{ .{}, .{} };
    const Cancel = struct {
        fn run(source: *tokens.StopSource, events: *[2]support.Event) void {
            for (events) |*event| event.wait();
            _ = source.requestStop();
        }
    };
    const thread = try std.Thread.spawn(.{}, Cancel.run, .{ &stop, &entered });
    defer thread.join();
    try t.expect((try ex.whenAny(.{
        support.AwaitStop{ .entered = &entered[0] },
        support.AwaitStop{ .entered = &entered[1] },
    }).syncWait(.{ .stop_token = stop.token() })) == null);
}

test "nested whenAll concatenates values while whenAny and tagged union callbacks stay single values" {
    const Choice = union(enum) { number: i64, empty };
    const Make = struct {
        pub fn call(_: @This(), n: i64) Choice {
            return .{ .number = n };
        }
    };
    const Read = struct {
        pub fn call(_: @This(), choice: Choice) i64 {
            return switch (choice) {
                .number => |n| n,
                .empty => 0,
            };
        }
    };
    try t.expectEqual(42, (try ex.just(42).then(Make, .{}).then(Read, .{}).syncWait(.{})).?[0]);
    const task = ex.whenAll(.{
        ex.whenAll(.{ ex.just(20), ex.just(22) }),
        ex.whenAny(.{ .nested = ex.whenAny(.{ .number = ex.just(42) }) }),
    });
    const values = (try task.syncWait(.{})).?;
    try t.expectEqual(20, values[0]);
    try t.expectEqual(22, values[1]);
    try t.expectEqual(42, values[2]);
}
