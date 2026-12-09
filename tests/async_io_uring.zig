const std = @import("std");
const ex = @import("zigexec");
const linux = std.os.linux;
const t = std.testing;
const C = *ex.IoUring;
const Empty = ex.Values(.{});

const Terminal = struct {
    loop: ex.RunLoop = .{},
    token: ex.StopToken = .{},
    error_result: ?anyerror = null,
    stopped: bool = false,

    pub fn getEnv(self: *@This()) ex.Env {
        return .{ .allocator = t.allocator, .stop_token = self.token };
    }
    pub fn setValue(self: *@This(), _: *const Empty) void {
        self.loop.finish();
    }
    pub fn setError(self: *@This(), err: anyerror) void {
        self.error_result = err;
        self.loop.finish();
    }
    pub fn setStopped(self: *@This()) void {
        self.stopped = true;
        self.loop.finish();
    }
};

fn unixConnect(endpoint: ex.net.Address) !i32 {
    const sock = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(sock);
    errdefer _ = linux.close(fd);
    var address = try endpoint.encode();
    if (linux.errno(linux.connect(fd, address.ptr(), address.len)) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

fn echoRound(fd: i32) !void {
    try t.expectEqual(1, linux.write(fd, "x", 1));
    var ready: [1]linux.pollfd = .{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    // Keep failures bounded if the service stops dispatching.
    try t.expectEqual(1, linux.poll(&ready, 1, 3000));
    var result: [1]u8 = undefined;
    try t.expectEqual(1, linux.read(fd, &result, 1));
    try t.expectEqualStrings("x", &result);
}

test "serve admits only a bounded number of sessions and cancellation leaves another service alive" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 4 });
    defer context.deinit();
    const P = @TypeOf(ex.net.preconnection(.{}, ex.net.framing.byteStream(.{})));
    const Stream = P.Connection.View;
    const Handler = struct {
        count: *std.atomic.Value(usize),
        const Consume = struct {
            stream: Stream,
            pub fn call(self: @This(), frame: Stream.Message) Stream.Send {
                return self.stream.send(frame.payload, .{});
            }
        };
        pub fn call(self: @This(), stream: Stream) ex.seq.IgnoreAllValues(ex.seq.TransformEach(Stream.Messages, ex.Upstream.LetValue(Consume))) {
            _ = self.count.fetchAdd(1, .release);
            return stream.messages(.{}).transformEach(ex.upstream().letValue(Consume, .{ .stream = stream })).ignoreAllValues();
        }
    };
    var first_count: std.atomic.Value(usize) = .init(0);
    var second_count: std.atomic.Value(usize) = .init(0);
    var stop_first: ex.StopSource = .{};
    defer stop_first.deinit();
    var stop_second: ex.StopSource = .{};
    defer stop_second.deinit();
    var first: Terminal = .{ .token = stop_first.token() };
    var second: Terminal = .{ .token = stop_second.token() };
    var name_buffer: [2][64]u8 = undefined;
    const a = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name_buffer[0], "zigexec-serve-a-{d}", .{linux.getpid()}));
    const b = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name_buffer[1], "zigexec-serve-b-{d}", .{linux.getpid()}));
    var listener_a: P.Listener = .{};
    var listener_b: P.Listener = .{};
    _ = try ex.net.preconnection(.{ .local = a, .security = .plaintext }, ex.net.framing.byteStream(.{})).listen(context, &listener_a, .{}).syncWait(.{});
    defer _ = listener_a.close().syncWait(.{}) catch unreachable;
    _ = try ex.net.preconnection(.{ .local = b, .security = .plaintext }, ex.net.framing.byteStream(.{})).listen(context, &listener_b, .{}).syncWait(.{});
    defer _ = listener_b.close().syncWait(.{}) catch unreachable;
    const left = ex.net.serve(listener_a.view(), .{ .max_connections = 1, .provided_buffers = .{ .group = 9, .count = 2 } }, Handler{ .count = &first_count });
    const right = ex.net.serve(listener_b.view(), .{ .max_connections = 2 }, Handler{ .count = &second_count });
    var left_op: ex.Connection(@TypeOf(left), *Terminal) = undefined;
    var right_op: ex.Connection(@TypeOf(right), *Terminal) = undefined;
    ex.connectInto(&left_op, left, &first);
    left_op.start();
    defer {
        _ = stop_first.requestStop();
        first.loop.run();
    }
    ex.connectInto(&right_op, right, &second);
    right_op.start();
    defer {
        _ = stop_second.requestStop();
        second.loop.run();
    }
    const one = try unixConnect(a.address);
    defer _ = linux.close(one);
    try echoRound(one);
    const queued = try unixConnect(a.address);
    defer _ = linux.close(queued);
    try t.expectEqual(1, first_count.load(.acquire));
    const other = try unixConnect(b.address);
    defer _ = linux.close(other);
    try echoRound(other);
    _ = linux.shutdown(one, linux.SHUT.WR);
    try echoRound(queued);
    try t.expectEqual(2, first_count.load(.acquire));
    _ = stop_first.requestStop();
    first.loop.run();
    if (first.error_result) |err| return err;
    try t.expect(first.stopped);
    try echoRound(other);
    _ = stop_second.requestStop();
    second.loop.run();
    if (second.error_result) |err| return err;
    try t.expect(second.stopped);
}

test "multishot acknowledges a borrowed item off reactor and close waits for retirement" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 4 });
    defer context.deinit();
    const Worker = ex.ThreadPool;
    const pool_worker = try Worker.init(t.allocator, 1);
    defer pool_worker.deinit();
    const BufferPool = ex.IoUring.ProvidedBufferPool;
    const Issue = struct {
        context: C,
        pub fn call(self: @This()) !BufferPool {
            return BufferPool.init(t.allocator, self.context, 6, 2, true);
        }
    };
    const RetirePool = struct {
        pool: *BufferPool,
        pub fn call(self: @This()) void {
            self.pool.deinit();
        }
    };
    var pool = (try context.getScheduler().schedule().then(Issue, .{context}).syncWait(.{})).?[0];
    defer _ = context.getScheduler().schedule().then(RetirePool, .{&pool}).syncWait(.{}) catch unreachable;

    var sockets: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)));
    defer _ = linux.close(sockets[1]);
    const P = @TypeOf(ex.net.preconnection(.{}, ex.net.framing.byteStream(.{})));
    const Stream = P.Connection.View;
    var owner: P.Connection = .{};
    try owner.reserve();
    owner.install(context, sockets[0], ex.net.framing.byteStream(.{}), t.allocator, null, true);
    owner.setReceivePool(&pool);
    var gate = try ex.sync.Semaphore.init(0, 1);
    var entered: ex.RunLoop = .{};
    const Handler = struct {
        entered: *ex.RunLoop,
        gate: *ex.sync.Semaphore,
        worker: Worker.Scheduler,
        const Work = struct {
            bytes: []const u8,
            entered: *ex.RunLoop,
            gate: *ex.sync.Semaphore,
            pub fn call(self: @This()) !void {
                self.entered.finish();
                _ = try self.gate.acquire().syncWait(.{});
                try t.expectEqualStrings("chunk", self.bytes);
            }
        };
        const Body = ex.Just(.{}).Then(Work);
        pub fn call(self: @This(), frame: Stream.Message) ex.StartsOn(Worker.Scheduler, Body) {
            return ex.startsOn(self.worker, ex.just(.{}).then(Work, .{ frame.payload, self.entered, self.gate }));
        }
    };
    const sequence = owner.view().messages(.{}).transformEach(ex.upstream().letValue(Handler, .{ .entered = &entered, .gate = &gate, .worker = pool_worker.getScheduler() })).ignoreAllValues();
    var done: Terminal = .{};
    var op: ex.Connection(@TypeOf(sequence), *Terminal) = undefined;
    ex.connectInto(&op, sequence, &done);
    op.start();
    try t.expectEqual(5, linux.write(sockets[1], "chunk", 5));
    entered.run();
    var closed: Terminal = .{};
    const close = owner.close();
    var close_op: ex.Connection(@TypeOf(close), *Terminal) = undefined;
    ex.connectInto(&close_op, close, &closed);
    close_op.start();
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(sockets[0], linux.F.GETFD, 0)));
    try gate.release();
    done.loop.run();
    closed.loop.run();
    if (done.error_result) |err| return err;
    if (closed.error_result) |err| return err;
    try t.expect(done.stopped);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(sockets[0], linux.F.GETFD, 0)));
}

test "deadline retires a pending receive before reusing the buffer" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2, .completion_entries = 8 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)));
    defer _ = linux.close(sockets[0]);
    defer _ = linux.close(sockets[1]);
    var buffer: [4]u8 = undefined;
    try t.expectError(error.TimedOut, ex.time.withTimeout(context, ex.io.recv(context, sockets[0], &buffer, 0), std.time.ns_per_ms).syncWait(.{}));
    try t.expectEqual(4, linux.write(sockets[1], "kept", 4));
    _ = try ex.io.recvExact(context, sockets[0], &buffer).syncWait(.{});
    try t.expectEqualStrings("kept", &buffer);
}

test "closing a listener cancels its waiting accept and restores the output slot" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const pc = ex.net.preconnection(.{ .local = ex.net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, ex.net.framing.byteStream(.{}));
    const P = @TypeOf(pc);
    var listener: P.Listener = .{};
    var owner: P.Connection = .{};
    _ = try pc.listen(context, &listener, .{}).syncWait(.{});
    const accept = listener.view().accept(&owner);
    var terminal: Terminal = .{};
    var operation: ex.Connection(@TypeOf(accept), *Terminal) = undefined;
    ex.connectInto(&operation, accept, &terminal);
    operation.start();
    try t.expectError(error.ResourceBusy, accept.syncWait(.{}));
    _ = try listener.close().syncWait(.{});
    terminal.loop.run();
    try t.expect(terminal.stopped);
    try t.expectError(error.ResourceClosed, owner.close().syncWait(.{}));
}
