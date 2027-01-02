test {
    _ = @import("network_api.zig");
}
const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const linux = std.os.linux;
const t = std.testing;
const Event = @import("support.zig").Event;
fn fd(result: usize) !i32 {
    if (linux.errno(result) != .SUCCESS) return error.FixtureSyscallFailed;
    return @intCast(result);
}
fn checked(result: usize) !void {
    if (linux.errno(result) != .SUCCESS) return error.FixtureSyscallFailed;
}

test "syncWait drives local submission and async scope children on the calling thread" {
    const ctx = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer ctx.deinit();
    try t.expect(ctx.isReactorThread());
    const Job = struct {
        fn record(ids: *[2]std.Thread.Id, index: usize) void {
            ids[index] = std.Thread.getCurrentId();
        }
        fn launch(context: *ex.IoUring, ids: *[2]std.Thread.Id, scope: ex.AsyncScopeToken) !void {
            try scope.spawn(context.getScheduler().scheduleNop().then(record, .{ ids, @as(usize, 0) }));
            try t.expectEqual(1, context.active_count);
            try t.expect(context.request_inbox.isEmpty());
            try scope.spawn(ex.io.sleepFor(context, std.time.ns_per_ms).then(record, .{ ids, @as(usize, 1) }));
        }
    };
    var ids: [2]std.Thread.Id = @splat(0);
    const work = ex.just(.{}).letAsyncScope(Job.launch, .{ ctx, &ids });
    _ = try work.syncWait(.{ .allocator = t.allocator });
    for (ids) |id| try t.expectEqual(std.Thread.getCurrentId(), id);
}

test "onWith returns to the I/O owner and affine honors the start scheduler" {
    const ctx = try ex.IoUring.init(t.allocator, .{});
    defer ctx.deinit();
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    const Probe = struct {
        fn here() std.Thread.Id {
            return std.Thread.getCurrentId();
        }
        fn back(worker: std.Thread.Id) !std.Thread.Id {
            try t.expect(worker != here());
            return here();
        }
        pub fn call(_: @This(), upstream: anytype) @TypeOf(upstream).Then(here, .{}) {
            return upstream.then(here, .{});
        }
    };
    const owner = Probe.here();
    const io = ctx.getScheduler().scheduleNop();
    try t.expectEqual(ctx.getScheduler(), ex.getCompletionScheduler(io));
    const round_trip = io.onWith(pool.getScheduler(), Probe{}).then(Probe.back, .{});
    // Return to the I/O scheduler even when the start scheduler is inline.
    try t.expectEqual(owner, (try round_trip.syncWait(.{ .start_scheduler = ex.InlineScheduler{} })).?[0]);
    const work = io.continuesOn(pool.getScheduler()).then(Probe.here, .{}).affine().then(Probe.back, .{});
    try t.expectEqual(owner, (try work.syncWait(.{})).?[0]);
    try t.expectEqual(owner, (try work.syncWait(.{ .start_scheduler = ctx.getScheduler() })).?[0]);
    const remote = io.startsOn(pool.getScheduler()).then(Probe.here, .{});
    try t.expectEqual(owner, (try remote.syncWait(.{})).?[0]);
}

test "one caller waits for timers from multiple rings and resumes with one ring" {
    const a = try ex.IoUring.init(t.allocator, .{});
    defer a.deinit();
    {
        const b = try ex.IoUring.init(t.allocator, .{ .defer_taskrun = false });
        defer b.deinit();
        _ = try ex.whenAll(.{
            ex.io.sleepFor(a, 2 * std.time.ns_per_ms),
            ex.io.sleepFor(b, std.time.ns_per_ms),
        }).syncWait(.{});
    }
    _ = try a.getScheduler().scheduleNop().syncWait(.{});
}

test "remote submission and RunLoop.finish wake an idle owner with one or two rings" {
    const Worker = struct {
        fn run(ctx: *ex.IoUring, loop: *ex.RunLoop) void {
            // The owner has nothing to do until this thread submits.
            while (!ctx.sleeping.load(.seq_cst)) std.atomic.spinLoopHint();
            const work = ctx.getScheduler().scheduleNop().then(std.Thread.getCurrentId, .{});
            const completed = work.syncWait(.{}) catch @panic("remote submission failed");
            if (completed.?[0] != ctx.owner.?) @panic("CQE ran off the owner");
            while (!ctx.sleeping.load(.seq_cst)) std.atomic.spinLoopHint();
            loop.finish();
        }
    };
    const a = try ex.IoUring.init(t.allocator, .{});
    defer a.deinit();
    for ([_]bool{ false, true }) |multiple| {
        const b = if (multiple) try ex.IoUring.init(t.allocator, .{}) else null;
        defer if (b) |ctx| ctx.deinit();
        var loop: ex.RunLoop = .{};
        const worker = try std.Thread.spawn(.{}, Worker.run, .{ a, &loop });
        loop.run();
        worker.join();
        if (b) |ctx| ctx.shutdown();
        _ = try ex.io.sleepFor(a, std.time.ns_per_ms).syncWait(.{});
    }
}

test "io_uring schedules and performs real file I/O and EOF" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    try t.expect((try context.getScheduler().schedule().syncWait(.{})) != null);
    const file = try fd(linux.memfd_create("zigexec-test", linux.MFD.CLOEXEC));
    defer _ = linux.close(file);
    try t.expectEqual(5, (try ex.io.writeSome(context, file, "hello", 0).syncWait(.{})).?[0]);
    var buffer: [16]u8 = undefined;
    const n = (try ex.io.readSome(context, file, &buffer, 0).syncWait(.{})).?[0];
    try t.expectEqualStrings("hello", buffer[0..n]);
    try t.expectEqual(0, (try ex.io.readSome(context, file, &buffer, 100).syncWait(.{})).?[0]);
    try t.expect((try ex.io.fsync(context, file).syncWait(.{})) != null);
}

test "repeat reuses a cancellable io_uring request after each completion" {
    const Rounds = struct {
        fn done(count: *usize) bool {
            count.* += 1;
            return count.* == 128;
        }
    };
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var count: usize = 0;
    const loop = context.getScheduler().scheduleNop().then(Rounds.done, .{&count}).repeatUntil();
    try t.expect((try loop.syncWait(.{ .stop_token = stop.token() })) != null);
    try t.expectEqual(128, count);
}

test "io_uring opens closes and reports kernel errors" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const flags: u32 = @bitCast(linux.O{ .CLOEXEC = true });
    const file = (try ex.io.openAt(context, linux.AT.FDCWD, "/dev/null", flags, 0).syncWait(.{ .allocator = std.testing.allocator })).?[0];
    _ = try ex.io.close(context, file).syncWait(.{ .allocator = std.testing.allocator });
    var buffer: [1]u8 = undefined;
    try t.expectError(error.BadFileDescriptor, ex.io.readSome(context, -1, &buffer, 0).syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectError(error.FileNotFound, ex.io.openAt(context, linux.AT.FDCWD, "/zigexec-does-not-exist/no-file", flags, 0).syncWait(.{ .allocator = std.testing.allocator }));
}

test "io_uring timers complete and support pre-start cancellation" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    _ = try ex.io.sleepFor(context, std.time.ns_per_ms).syncWait(.{ .allocator = std.testing.allocator });
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expectEqual(null, try ex.io.sleepFor(context, 60 * std.time.ns_per_s).withStopToken(stop.token()).syncWait(.{ .allocator = std.testing.allocator }));
}

test "socket send and recv overlap even with a two-entry ring" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    var buffer: [4]u8 = undefined;
    const result = (try ex.whenAll(.{
        ex.io.recv(context, sockets[0], &buffer, 0),
        ex.io.send(context, sockets[1], "ping", 0),
    }).syncWait(.{ .allocator = std.testing.allocator })).?;
    try t.expectEqual(4, result[0]);
    try t.expectEqual(4, result[1]);
    try t.expectEqualStrings("ping", &buffer);
}

test "stop callback cancels a pending socket receive and a long timer" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    var buffer: [8]u8 = undefined;
    var source: tokens.StopSource = .{};
    defer source.deinit();
    const Cancel = struct {
        source: *tokens.StopSource,
        pub fn call(self: @This()) void {
            _ = self.source.requestStop();
        }
    };
    const work = ex.whenAll(.{
        ex.whenAll(.{ ex.io.recv(context, sockets[0], &buffer, 0), ex.io.sleepFor(context, 60 * std.time.ns_per_s) }).withStopToken(source.token()),
        ex.io.sleepFor(context, std.time.ns_per_ms).then(Cancel, .{ .source = &source }),
    });
    try t.expectEqual(null, try work.syncWait(.{ .allocator = std.testing.allocator }));
}

test "queued stop completion can cancel in-flight work before the reactor sleeps" {
    const Fixture = struct {
        context: *ex.IoUring,
        timer: ex.IoUring.Request = undefined,
        queued: ex.IoUring.Request = undefined,
        trigger: ex.IoUring.Request = undefined,
        result: ex.io.Result = undefined,
        remaining: usize = 2,
        done: ex.RunLoop = .{},

        fn onTrigger(ptr: *anyopaque, result: ex.io.Result) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (result != .value) @panic("trigger did not expire");
            self.context.cancel(&self.queued);
            self.context.submit(&self.queued);
        }
        fn onQueued(ptr: *anyopaque, result: ex.io.Result) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (result != .stopped) @panic("queued request was not stopped");
            self.context.cancel(&self.timer);
            self.finishOne();
        }
        fn onTimer(ptr: *anyopaque, result: ex.io.Result) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.result = result;
            self.finishOne();
        }
        fn finishOne(self: *@This()) void {
            self.remaining -= 1;
            if (self.remaining == 0) self.done.finish();
        }
    };
    for ([_]bool{ true, false }) |defer_taskrun| {
        const context = try ex.IoUring.init(t.allocator, .{ .defer_taskrun = defer_taskrun });
        defer context.deinit();
        var fixture: Fixture = .{ .context = context };
        fixture.timer = .{
            .description = .{ .sleep = 500 * std.time.ns_per_ms },
            .context = &fixture,
            .complete = Fixture.onTimer,
            .cancellable = true,
        };
        fixture.queued = .{
            .description = .nop,
            .context = &fixture,
            .complete = Fixture.onQueued,
            .cancellable = true,
        };
        // Trigger from a CQE after the inbox wake has drained. The pre-cancelled
        // NOP completes during queue cleanup, after the active cancel scan.
        fixture.trigger = .{
            .description = .{ .sleep = 20 * std.time.ns_per_ms },
            .context = &fixture,
            .complete = Fixture.onTrigger,
        };
        context.submit(&fixture.timer);
        context.submit(&fixture.trigger);
        fixture.done.run();
        try t.expectEqual(.stopped, std.meta.activeTag(fixture.result));
    }
}

test "shutdown cancels outstanding work and rejects new submissions" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const Receiver = struct {
        done: ex.RunLoop = .{},
        stopped: bool = false,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!@Tuple(&.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected error");
            };
            defer self.completeOwnership();
            @panic("unexpected timer expiration");
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            self.stopped = true;
        }
        fn completeOwnership(self: *@This()) void {
            self.done.finish();
        }
    };
    var receiver: Receiver = .{};
    var sender = ex.io.sleepFor(context, 60 * std.time.ns_per_s);
    var operation: connections.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
    connections.connectInto(&operation, &sender, &receiver);
    operation.start();
    context.shutdown();
    receiver.done.run();
    try t.expect(receiver.stopped);
    try t.expectError(error.ContextClosed, ex.io.sleepFor(context, 1).syncWait(.{ .allocator = std.testing.allocator }));
}

test "io_uring connect and accept use real loopback sockets" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const listener = try fd(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(listener);
    var address: linux.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try checked(linux.bind(listener, @ptrCast(&address), @sizeOf(@TypeOf(address))));
    try checked(linux.listen(listener, 8));
    var length: linux.socklen_t = @sizeOf(@TypeOf(address));
    try checked(linux.getsockname(listener, @ptrCast(&address), &length));
    const client = try fd(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(client);
    const result = (try ex.whenAll(.{
        ex.io.accept(context, listener, linux.SOCK.CLOEXEC),
        ex.io.connect(context, client, @ptrCast(&address), length),
    }).syncWait(.{ .allocator = std.testing.allocator })).?;
    defer _ = linux.close(result[0]);
    var buffer: [2]u8 = undefined;
    _ = try ex.whenAll(.{ ex.io.send(context, client, "ok", 0), ex.io.recv(context, result[0], &buffer, 0) }).syncWait(.{ .allocator = std.testing.allocator });
    try t.expectEqualStrings("ok", &buffer);
}

test "io_uring initialization rejects invalid size and reports allocation failure" {
    try t.expectError(error.InvalidRingSize, ex.IoUring.init(t.allocator, .{ .entries = 1 }));
    try t.expectError(error.InvalidRingSize, ex.IoUring.init(t.allocator, .{ .entries = 3 }));
    try t.expectError(error.OutOfMemory, ex.IoUring.init(t.failing_allocator, .{}));
}

test "queue pressure flushes blocking receives before their later send" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    const count = 128;
    var buffers: [count][1]u8 = undefined;
    const Receiver = struct {
        remaining: std.atomic.Value(usize) = .init(count),
        failed: std.atomic.Value(bool) = .init(false),
        done: ex.RunLoop = .{},
        fn completeOwnership(self: *@This()) void {
            if (self.remaining.fetchSub(1, .acq_rel) == 1) self.done.finish();
        }
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!@Tuple(&.{usize})) void {
            const value = result catch {
                defer self.completeOwnership();
                self.failed.store(true, .release);
                return;
            };
            defer self.completeOwnership();
            if (value[0] != 1) self.failed.store(true, .release);
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            self.failed.store(true, .release);
        }
    };
    var receiver: Receiver = .{};
    const Operation = connections.Connection(@TypeOf(ex.io.recv(context, sockets[0], &buffers[0], 0)), *Receiver);
    var operations: [count]Operation = undefined;
    for (&operations, &buffers) |*operation, *buffer| {
        var sender = ex.io.recv(context, sockets[0], buffer, 0);
        connections.connectInto(operation, &sender, &receiver);
        operation.start();
    }
    const data: [count]u8 = @splat('x');
    try t.expectEqual(count, (try ex.io.send(context, sockets[1], &data, 0).syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    receiver.done.run();
    try t.expect(!receiver.failed.load(.acquire));
    for (buffers) |buffer| try t.expectEqual(@as(u8, 'x'), buffer[0]);
}

test "repeated in-flight cancellation safely reuses operation addresses" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    const Receiver = struct {
        done: ex.RunLoop = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!@Tuple(&.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected timer error");
            };
            defer self.completeOwnership();
            @panic("timer unexpectedly elapsed");
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            self.done.finish();
        }
    };
    for (0..100) |_| {
        var source: tokens.StopSource = .{};
        var receiver: Receiver = .{};
        var sender = ex.io.sleepFor(context, 60 * std.time.ns_per_s).withStopToken(source.token());
        var operation: connections.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
        connections.connectInto(&operation, &sender, &receiver);
        operation.start();
        _ = try context.getScheduler().scheduleNop().syncWait(.{ .allocator = std.testing.allocator });
        _ = source.requestStop();
        receiver.done.run();
        source.deinit();
    }
}

test "I/O completion may release its root connection" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var sender = ex.io.sleepFor(context, std.time.ns_per_ms);
    const Receiver = struct {
        const Operation = connections.Connection(@TypeOf(sender), *@This());
        operation: *Operation,
        done: ex.RunLoop = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!@Tuple(&.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected I/O error");
            };
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            t.allocator.destroy(self.operation);
            self.done.finish();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stopped");
        }
    };
    const Operation = Receiver.Operation;
    const operation = try t.allocator.create(Operation);
    var receiver: Receiver = .{ .operation = operation };
    connections.connectInto(operation, &sender, &receiver);
    operation.start();
    receiver.done.run();
}

test "a shared timer executes once and survives owner release during pending I/O" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var shared = try ex.io.sleepFor(context, std.time.ns_per_ms).split(t.allocator);
    const Receiver = struct {
        done: ex.RunLoop = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected I/O error");
            };
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            self.done.finish();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stopped");
        }
    };
    var receiver: Receiver = .{};
    var sender = ex.whenAll(.{ shared.sender(), shared.sender() });
    var operation: connections.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
    connections.connectInto(&operation, &sender, &receiver);
    operation.start();
    shared.deinit();
    receiver.done.run();
}

test "reactor callbacks can request shutdown during a run loop turn" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const Shutdown = struct {
        context: *ex.IoUring,
        pub fn call(self: @This()) void {
            self.context.shutdown();
        }
    };
    _ = try context.getScheduler().schedule().then(Shutdown, .{ .context = context }).syncWait(.{ .allocator = std.testing.allocator });
    try t.expectError(error.ContextClosed, context.getScheduler().schedule().syncWait(.{ .allocator = std.testing.allocator }));
}

test "invalid buffers are rejected before kernel submission" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var byte: u8 = 0;
    const buffer = @as([*]u8, @ptrCast(&byte))[0 .. @as(usize, std.math.maxInt(u32)) + 1];
    try t.expectError(error.InvalidBufferLength, ex.io.readSome(context, -1, buffer, 0).syncWait(.{ .allocator = std.testing.allocator }));
}

test "scoped io_uring chain forwards allocated slices and retains factory-owned buffers" {
    const Io = ex.io.For(*ex.IoUring);
    const Buffer = [5]u8;
    const Write = struct {
        context: *ex.IoUring,
        file: i32,
        pub fn call(self: @This(), bytes: []const u8) Io.WriteSome {
            return Io.writeSome(self.context, self.file, bytes, 0);
        }
    };
    const Read = struct {
        context: *ex.IoUring,
        file: i32,
        observed: *?*Buffer,
        buffer: Buffer = undefined,
        pub fn call(self: *@This(), count: usize) Io.ReadSome {
            self.observed.* = &self.buffer;
            return Io.readSome(self.context, self.file, self.buffer[0..count], 0);
        }
    };
    const Decode = struct {
        observed: *?*Buffer,
        pub fn call(self: @This(), count: usize) !usize {
            try t.expectEqualStrings("hello", self.observed.*.?[0..count]);
            return count;
        }
    };
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const file = try fd(linux.memfd_create("zigexec-scope", linux.MFD.CLOEXEC));
    defer _ = linux.close(file);
    var observed: ?*Buffer = null;
    const bytes = try t.allocator.dupe(u8, "hello");
    defer t.allocator.free(bytes);
    const task = ex.just(bytes)
        .letValue(Write, .{ context, file })
        .letValue(Read, .{ .context = context, .file = file, .observed = &observed })
        .then(Decode, .{&observed});
    try t.expectEqual(5, (try task.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    // observed is now expired; consumers must finish reading inside the scope.
}

test "task scope drains real I/O children after successful producer" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    const Handle = struct {
        pub fn call(_: @This(), err: anyerror) void {
            std.debug.panic("unexpected {s}", .{@errorName(err)});
        }
    };
    for (0..32) |_| try ex.spawn(ex.io.sleepFor(context, std.time.ns_per_ms).uponError(Handle, .{}), scope.getToken(), .{ .allocator = t.allocator });
    scope.close();
    try t.expect((try scope.join().syncWait(.{})) != null);
}

test "task scope producer failure cancels and retires pending kernel receives" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    const Discard = struct {
        pub fn call(_: @This(), _: usize) void {}
    };
    var buffers: [32][8]u8 = undefined;
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    const Handle = struct {
        pub fn call(_: @This(), err: anyerror) void {
            std.debug.panic("unexpected {s}", .{@errorName(err)});
        }
    };
    for (&buffers) |*buffer| try ex.spawn(ex.io.recv(context, sockets[0], buffer, 0).then(Discard, .{}).uponError(Handle, .{}), scope.getToken(), .{ .allocator = t.allocator });
    // Pass through the same reactor before failing the producer, so reads have
    // reached the kernel. Cancellation must wait for both target and cancel CQEs.
    const producer = context.getScheduler().scheduleNop().letValue(ex.justError(ex.Values(.{}), error.AcceptFailed), .{});
    try t.expectError(error.AcceptFailed, producer.syncWait(.{}));
    scope.close();
    scope.requestStop();
    _ = try scope.join().syncWait(.{});
}

test "counting join uses io_uring scheduler supplied by receiver environment" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const scheduler = context.getScheduler();
    const Current = struct {
        pub fn call(_: @This()) std.Thread.Id {
            return std.Thread.getCurrentId();
        }
    };
    const reactor_id = (try ex.schedule(scheduler).then(Current, .{}).syncWait(.{})).?[0];
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var association = scope.getToken().tryAssociate();
    const Capture = struct {
        scheduler: ex.StartScheduler,
        done: ex.RunLoop = .{},
        id: std.Thread.Id = undefined,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .start_scheduler = self.scheduler };
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("unexpected scheduling error");
            };
            defer self.completeOwnership();
            self.id = std.Thread.getCurrentId();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stopped");
        }
        fn completeOwnership(self: *@This()) void {
            self.done.finish();
        }
    };
    var capture: Capture = .{ .scheduler = ex.StartScheduler.init(&scheduler) };
    var join_sender = scope.join();
    var join: connections.Connection(@TypeOf(join_sender), @TypeOf(&capture)) = undefined;
    connections.connectInto(&join, &join_sender, &capture);
    join.start();
    association.deinit();
    capture.done.run();
    try t.expectEqual(reactor_id, capture.id);
}

test "io_uring erased start scheduler schedules and rejects after shutdown" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const scheduler = context.getScheduler();
    const erased = ex.StartScheduler.init(&scheduler);
    _ = try ex.schedule(erased).syncWait(.{});
    context.shutdown();
    try t.expectError(error.ContextClosed, ex.schedule(erased).syncWait(.{}));
}

test "shutdown drains typed and erased scheduler jobs accepted behind a busy reactor" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const scheduler = context.getScheduler();
    const erased = ex.StartScheduler.init(&scheduler);
    const Capture = struct {
        done: ex.RunLoop = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("accepted task lost");
            };
            defer self.completeOwnership();
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected cancellation");
        }
        fn completeOwnership(self: *@This()) void {
            self.done.finish();
        }
    };
    const Block = struct {
        entered: *Event,
        release: *Event,
        pub fn call(self: @This()) void {
            self.entered.set();
            self.release.wait();
        }
    };
    var entered: Event = .{};
    var release: Event = .{};
    var first: Capture = .{};
    var blocker_sender = ex.schedule(erased).then(Block, .{ &entered, &release });
    var blocker: connections.Connection(@TypeOf(blocker_sender), @TypeOf(&first)) = undefined;
    connections.connectInto(&blocker, &blocker_sender, &first);
    blocker.start();
    var captures: [2]Capture = @splat(.{});
    var typed_job: connections.Connection(ex.Schedule(ex.IoUring.Scheduler), *Capture) = undefined;
    var erased_job: connections.Connection(ex.Schedule(ex.StartScheduler), *Capture) = undefined;
    var typed_job_sender = scheduler.schedule();
    connections.connectInto(&typed_job, &typed_job_sender, &captures[0]);
    var erased_job_sender = ex.schedule(erased);
    connections.connectInto(&erased_job, &erased_job_sender, &captures[1]);
    const Submit = struct {
        fn run(ctx: *ex.IoUring, ready: *Event, released: *Event, typed: *@TypeOf(typed_job), dynamic: *@TypeOf(erased_job)) void {
            ready.wait();
            typed.start();
            dynamic.start();
            ctx.shutdown();
            released.set();
        }
    };
    const submitter = try std.Thread.spawn(.{}, Submit.run, .{ context, &entered, &release, &typed_job, &erased_job });
    defer submitter.join();
    first.done.run();
    for (&captures) |*capture| capture.done.run();
}

test "whenAny timeout drains cancelled recv before downstream reuses the buffer" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    var buffer: [4]u8 = undefined;
    const ReadAgain = struct {
        context: *ex.IoUring,
        socket: i32,
        peer: i32,
        buffer: []u8,
        pub fn call(self: @This(), result: anytype) ex.WhenAll(.{ ex.io.Recv(*ex.IoUring), ex.io.Send(*ex.IoUring) }) {
            std.safety.assert(result == .timeout);
            return ex.whenAll(.{
                ex.io.recv(self.context, self.socket, self.buffer, 0),
                ex.io.send(self.context, self.peer, "ping", 0),
            });
        }
    };
    for (0..10) |_| {
        const result = (try ex.whenAny(.{
            .read = ex.io.recv(context, sockets[0], &buffer, 0),
            .timeout = ex.io.sleepFor(context, std.time.ns_per_ms),
        }).letValue(ReadAgain, .{ context, sockets[0], sockets[1], &buffer }).syncWait(.{})).?;
        try t.expectEqual(4, result[0]);
        try t.expectEqualStrings("ping", &buffer);
    }
    _ = try ex.io.send(context, sockets[1], "pong", 0).syncWait(.{});
    const result = (try ex.whenAny(.{
        .read = ex.io.recv(context, sockets[0], &buffer, 0),
        .timeout = ex.io.sleepFor(context, 60 * std.time.ns_per_s),
    }).syncWait(.{})).?[0];
    try t.expect(result == .read);
    try t.expectEqual(4, result.read[0]);
    try t.expectEqualStrings("pong", &buffer);
}

const StopCapture = struct {
    context: *ex.IoUring,
    source: *tokens.StopSource,
    done: ex.RunLoop = .{},
    stopped_on_reactor: bool = false,
    succeeded: bool = false,

    pub fn getEnv(self: *@This()) environment.Env {
        return .{ .allocator = t.allocator, .stop_token = self.source.token() };
    }
    pub fn setValue(self: *@This(), result: anytype) void {
        _ = result catch return self.done.finish();
        self.succeeded = true;
        self.done.finish();
    }
    pub fn setStopped(self: *@This()) void {
        self.stopped_on_reactor = self.context.isReactorThread();
        self.done.finish();
    }
};

fn hasCallbacks(source: *tokens.StopSource) bool {
    source.mutex.lock();
    defer source.mutex.unlock();
    return source.callbacks.first != null;
}

test "one stop edge reaches local watches and a second reactor sharing the token" {
    const a = try ex.IoUring.init(t.allocator, .{});
    defer a.deinit();
    const b = try ex.IoUring.init(t.allocator, .{});
    defer b.deinit();
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var receivers = [_]StopCapture{ .{ .context = a, .source = &source }, .{ .context = b, .source = &source } };
    const Timer = @TypeOf(ex.io.sleepFor(a, 0).startsOn(a.getScheduler()));
    var ops: [2]connections.Connection(Timer, *StopCapture) = undefined;
    for (&ops, &receivers, 0..) |*op, *receiver, i| {
        const ctx = receiver.context;
        var timer = ex.io.sleepFor(ctx, 5 * std.time.ns_per_s).startsOn(ctx.getScheduler());
        connections.connectInto(op, &timer, receiver);
        op.start();
        // FIFO barrier after the timer was started on this reactor.
        _ = try ctx.getScheduler().schedule().syncWait(.{});
        try t.expectEqual(i == 1, hasCallbacks(&source));
    }
    try t.expect(source.requestStop());
    for (&receivers) |*receiver| {
        receiver.done.run();
        try t.expect(receiver.stopped_on_reactor);
    }
    try t.expect(!hasCallbacks(&source));
}

test "a queued stop check ignores an operation reused with another token" {
    const ctx = try ex.IoUring.init(t.allocator, .{});
    defer ctx.deinit();
    var first: tokens.StopSource = .{};
    defer first.deinit();
    var next: tokens.StopSource = .{};
    defer next.deinit();
    const Timer = @TypeOf(ex.io.sleepFor(ctx, 0));
    const State = struct {
        task: ex.ScheduleTask = .{ .run = run },
        timer: connections.Connection(Timer, *StopCapture) = undefined,
        receiver: *StopCapture,
        old: ?*tokens.StopSource = null,

        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            // Reconnect before the next turn can process the old stop edge.
            if (self.old) |source| _ = source.requestStop();
            var sender = ex.io.sleepFor(self.receiver.context, std.time.ns_per_ms);
            connections.connectInto(&self.timer, &sender, self.receiver);
            self.timer.start();
        }
    };
    var previous: StopCapture = .{ .context = ctx, .source = &first };
    var successor: StopCapture = .{ .context = ctx, .source = &next };
    var state: State = .{ .receiver = &previous };
    try ctx.getScheduler().submit(&state.task);
    previous.done.run();
    state.receiver = &successor;
    state.old = &first;
    try ctx.getScheduler().submit(&state.task);
    successor.done.run();
    try t.expect(previous.succeeded and successor.succeeded);
}

test "a stop source outlives the reactor that observed it" {
    var source: tokens.StopSource = .{};
    defer source.deinit();
    {
        const ctx = try ex.IoUring.init(t.allocator, .{});
        defer ctx.deinit();
        const timer = ex.io.sleepFor(ctx, std.time.ns_per_ms).startsOn(ctx.getScheduler());
        try t.expect((try timer.syncWait(.{ .stop_token = source.token() })) != null);
    }
    try t.expect(source.requestStop());
    try t.expect(!source.requestStop());
}

test "a stop racing the first local watch cannot be lost" {
    const ctx = try ex.IoUring.init(t.allocator, .{});
    defer ctx.deinit();
    const Timer = @TypeOf(ex.io.sleepFor(ctx, 0));
    const Race = struct {
        task: ex.ScheduleTask = .{ .run = run },
        op: connections.Connection(Timer, *StopCapture) = undefined,
        ready: std.atomic.Value(bool) = .init(false),

        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.ready.store(true, .release);
            self.op.start();
        }
        fn stop(self: *@This(), source: *tokens.StopSource) void {
            while (!self.ready.load(.acquire)) std.atomic.spinLoopHint();
            if (!source.requestStop()) @panic("unexpected repeated stop");
        }
    };
    for (0..128) |_| {
        var source: tokens.StopSource = .{};
        defer source.deinit();
        var receiver: StopCapture = .{ .context = ctx, .source = &source };
        var race: Race = .{};
        var timer = ex.io.sleepFor(ctx, 5 * std.time.ns_per_s);
        connections.connectInto(&race.op, &timer, &receiver);
        try ctx.getScheduler().submit(&race.task);
        const stopper = try std.Thread.spawn(.{}, Race.stop, .{ &race, &source });
        receiver.done.run();
        stopper.join();
        try t.expect(receiver.stopped_on_reactor);
    }
}

test "guarded plaintext receive observes parent stop and owner close without callbacks" {
    for ([_]u16{ 0, 1 }) |capacity| try checkGuardedReceive(capacity);
}

fn checkGuardedReceive(capacity: u16) !void {
    const ctx = try ex.IoUring.init(t.allocator, .{ .fixed_files = capacity });
    defer ctx.deinit();
    const format = ex.net.framing.byteStream(.{});
    const Owner = @TypeOf(ex.net.preconnection(.{ .security = .plaintext }, format)).Connection(*ex.IoUring);
    for ([_]bool{ false, true }) |close_owner| {
        var sockets: [2]i32 = undefined;
        try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
        defer _ = linux.close(sockets[1]);
        var owner: Owner = .{};
        try owner.adopt(ctx, sockets[0], format, t.allocator);
        try t.expectEqual(capacity != 0, owner.slot.registration != null);
        var source: tokens.StopSource = .{};
        defer source.deinit();
        var receiver: StopCapture = .{ .context = ctx, .source = &source };
        var buffer: [8]u8 = undefined;
        var read = owner.view().receiveInto(&buffer, .{}).startsOn(ctx.getScheduler());
        var op: connections.Connection(@TypeOf(read), *StopCapture) = undefined;
        connections.connectInto(&op, &read, &receiver);
        op.start();
        _ = try ctx.getScheduler().schedule().syncWait(.{});
        const used_callbacks = hasCallbacks(&source) or hasCallbacks(&owner.slot.control().stop);
        if (!close_owner) {
            try t.expect(source.requestStop());
            receiver.done.run();
        }
        _ = try owner.close().syncWait(.{});
        receiver.done.run();
        try t.expect(receiver.stopped_on_reactor);
        try t.expect(owner.slot.registration == null);
        try t.expectEqual(@as(usize, capacity), ctx.fixed_files.available);
        try t.expect(!used_callbacks);
        try t.expectEqual(!close_owner, source.token().stopRequested());
    }
}

test "event-triggered cancellation retries a full SQ and drains local submissions" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var source: tokens.StopSource = .{};
    defer source.deinit();
    const count = 128;
    const Capture = struct {
        remaining: std.atomic.Value(usize) = .init(count),
        done: ex.RunLoop = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch {
                defer self.completeOwnership();
                @panic("timer failed");
            };
            defer self.completeOwnership();
            @panic("timer elapsed");
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
        }
        fn completeOwnership(self: *@This()) void {
            if (self.remaining.fetchSub(1, .acq_rel) == 1) self.done.finish();
        }
    };
    // Start the timers together in one reactor task batch.
    const template = ex.io.sleepFor(context, 60 * std.time.ns_per_s).startsOn(context.getScheduler()).withStopToken(source.token());
    var capture: Capture = .{};
    var operations: [count]connections.Connection(@TypeOf(template), *Capture) = undefined;
    for (&operations) |*op| {
        var sender = template;
        connections.connectInto(op, &sender, &capture);
        op.start();
    }
    _ = try context.getScheduler().scheduleNop().syncWait(.{});
    _ = source.requestStop();
    capture.done.run();
}

test "reactor local scheduler submissions defer to the next batch without a wake" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    const State = struct {
        task: ex.ScheduleTask = .{ .run = run },
        scheduler: ex.IoUring.Scheduler,
        calls: usize = 0,
        done: ex.RunLoop = .{},
        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.calls += 1;
            if (self.calls == 10_000) return self.done.finish();
            const before = self.calls;
            self.scheduler.submit(task) catch @panic("unexpected shutdown");
            std.safety.assert(self.calls == before);
        }
    };
    var state: State = .{ .scheduler = context.getScheduler() };
    try state.scheduler.submit(&state.task);
    state.done.run();
    try t.expectEqual(10_000, state.calls);
}

test "both ring modes perform I/O, cancel in flight, and drain non-cancellable work on shutdown" {
    for ([_]bool{ true, false }) |defer_taskrun| {
        const context = try ex.IoUring.init(t.allocator, .{ .entries = 2, .defer_taskrun = defer_taskrun });
        defer context.deinit();
        var sockets: [2]i32 = undefined;
        try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
        defer _ = linux.close(sockets[0]);
        defer _ = linux.close(sockets[1]);

        var buffer: [4]u8 = undefined;
        const echoed = (try ex.whenAll(.{
            ex.io.recv(context, sockets[0], &buffer, 0),
            ex.io.send(context, sockets[1], "ping", 0),
        }).syncWait(.{})).?;
        try t.expectEqual(4, echoed[0]);
        try t.expectEqualStrings("ping", &buffer);

        // In flight, cancellable: reaches the kernel through the active list.
        var source: tokens.StopSource = .{};
        defer source.deinit();
        const Cancel = struct {
            source: *tokens.StopSource,
            pub fn call(self: @This()) void {
                _ = self.source.requestStop();
            }
        };
        try t.expectEqual(null, try ex.whenAll(.{
            ex.io.recv(context, sockets[0], &buffer, 0).withStopToken(source.token()),
            ex.io.sleepFor(context, std.time.ns_per_ms).then(Cancel, .{ .source = &source }),
        }).syncWait(.{}));

        // In flight, not cancellable (unstoppable env): only shutdown's single
        // cancel-all can reach it, since it never joins the active list.
        const Receiver = struct {
            done: ex.RunLoop = .{},
            stopped: bool = false,
            pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
                return .{};
            }
            pub fn setValue(self: *@This(), _: anyerror!@Tuple(&.{usize})) void {
                self.done.finish();
            }
            pub fn setStopped(self: *@This()) void {
                self.stopped = true;
                self.done.finish();
            }
        };
        var receiver: Receiver = .{};
        var pending = ex.io.recv(context, sockets[0], &buffer, 0);
        var operation: connections.Connection(@TypeOf(pending), *Receiver) = undefined;
        connections.connectInto(&operation, &pending, &receiver);
        operation.start();
        // Submitted in the same reactor batch as, and before, this nop.
        _ = try context.getScheduler().scheduleNop().syncWait(.{});
        context.shutdown();
        receiver.done.run();
        try t.expect(receiver.stopped);
    }
}

test "whenAll writes indexed blocks beyond 4 GiB without reordering in memory" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const file = try fd(linux.memfd_create("zigexec-indexed", linux.MFD.CLOEXEC));
    defer _ = linux.close(file);
    const File = ex.fs.FileView(*ex.IoUring);
    const view: File = .{ .context = context, .fd = file };
    const base: u64 = 1 << 32;
    _ = (try ex.whenAll(.{
        view.writeAllAt("BB", base + 2),
        view.writeAllAt("CC", base + 4),
        view.writeAllAt("AA", base),
    }).syncWait(.{})).?;
    var actual: [6]u8 = undefined;
    _ = (try view.readExactAt(&actual, base).syncWait(.{})).?;
    try t.expectEqualStrings("AABBCC", &actual);
}

test "file exact transfers preserve position and stream exact receive reports premature EOF" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const file = try fd(linux.memfd_create("zigexec-transfer", linux.MFD.CLOEXEC));
    defer _ = linux.close(file);
    const Io = ex.io.For(*ex.IoUring);
    try t.expectEqual(3, (try Io.writeAll(context, file, "abc", 2).syncWait(.{})).?[0]);
    var buf: [5]u8 = undefined;
    try t.expectEqual(5, (try Io.readExact(context, file, &buf, 0).syncWait(.{})).?[0]);
    try t.expectEqualStrings("\x00\x00abc", &buf);
    try t.expectError(error.UnexpectedEof, Io.readExact(context, file, &buf, 2).syncWait(.{}));

    var sockets: [2]i32 = undefined;
    try checked(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    _ = try ex.io.sendAll(context, sockets[0], "hello!", 0).syncWait(.{});
    try checked(linux.shutdown(sockets[0], 1));
    try t.expectEqual(5, (try Io.recvExact(context, sockets[1], &buf).syncWait(.{})).?[0]);
    try t.expectEqualStrings("hello", &buf);
    try t.expectError(error.UnexpectedEof, Io.recvExact(context, sockets[1], &buf).syncWait(.{}));
    try t.expectEqual(@as(u8, '!'), buf[0]);
}

test "concurrent cross-thread cancellation completes every active request without loss" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 32 });
    defer context.deinit();
    const count = 48;
    const SleepSender = @TypeOf(ex.io.sleepFor(context, 0));
    const State = struct {
        stop: tokens.StopSource = .{},
        done: ex.RunLoop = .{},
        stopped: bool = false,
        op: connections.Connection(SleepSender, *@This()) = undefined,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .stop_token = self.stop.token() };
        }
        pub fn setValue(_: *@This(), result: anyerror!@Tuple(&.{})) void {
            _ = result catch |err| {
                std.debug.panic("unexpected timer error {s}", .{@errorName(err)});
                return;
            };
            @panic("timer should have been canceled");
        }
        pub fn setStopped(self: *@This()) void {
            self.stopped = true;
            self.done.finish();
        }
    };
    var items: [count]State = @splat(.{});
    for (&items) |*item| {
        var sender = ex.io.sleepFor(context, 10 * std.time.ns_per_s);
        connections.connectInto(&item.op, &sender, item);
        item.op.start();
    }
    const Canceler = struct {
        fn run(slice: []State) void {
            for (slice) |*item| _ = item.stop.requestStop();
        }
    };
    _ = try context.getScheduler().scheduleNop().syncWait(.{});
    const t1 = try std.Thread.spawn(.{}, Canceler.run, .{items[0 .. count / 2]});
    const t2 = try std.Thread.spawn(.{}, Canceler.run, .{items[count / 2 ..]});
    t1.join();
    t2.join();
    for (&items) |*item| {
        item.done.run();
        item.stop.deinit();
        try t.expect(item.stopped);
    }
}

test {
    _ = @import("async_io_uring.zig");
}
