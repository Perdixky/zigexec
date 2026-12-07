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

fn unixConnect(endpoint: ex.net.Endpoint) !i32 {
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
    const Stream = ex.net.TcpStreamView(C);
    const Handler = struct {
        count: *std.atomic.Value(usize),
        const Consume = struct {
            stream: Stream,
            pub fn call(self: @This(), bytes: []const u8) Stream.SendAll {
                return self.stream.sendAll(bytes);
            }
        };
        pub fn call(self: @This(), stream: Stream) ex.seq.IgnoreAllValues(ex.seq.TransformEach(Stream.Chunks, ex.Upstream.LetValue(Consume))) {
            _ = self.count.fetchAdd(1, .release);
            return stream.chunks(.{}).transformEach(ex.upstream().letValue(Consume, .{ .stream = stream })).ignoreAllValues();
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
    const left = ex.net.serve(context, a, .{ .max_connections = 1, .provided_buffers = .{ .group = 9, .count = 2 } }, Handler{ .count = &first_count });
    const right = ex.net.serve(context, b, .{ .max_connections = 2 }, Handler{ .count = &second_count });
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
    const one = try unixConnect(a);
    defer _ = linux.close(one);
    try echoRound(one);
    const queued = try unixConnect(a);
    defer _ = linux.close(queued);
    try t.expectEqual(1, first_count.load(.acquire));
    const other = try unixConnect(b);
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
    var owner: ex.net.TcpStream(C) = .{};
    owner.adopt(context, sockets[0]);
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
        pub fn call(self: @This(), bytes: []const u8) ex.StartsOn(Worker.Scheduler, Body) {
            return ex.startsOn(self.worker, ex.just(.{}).then(Work, .{ bytes, self.entered, self.gate }));
        }
    };
    const sequence = owner.view().chunks(.{ .pool = &pool }).transformEach(ex.upstream().letValue(Handler, .{ .entered = &entered, .gate = &gate, .worker = pool_worker.getScheduler() })).ignoreAllValues();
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

test "discarded owning listen result releases the Unix address before downstream continues" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var name: [64]u8 = undefined;
    const endpoint = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name, "zigexec-ticket-{d}", .{linux.getpid()}));
    const Acquire = ex.net.Listen(C);
    // Model an acquisition already past its cancellation point when another
    // branch wins. The resulting slot still needs to close before publication.
    const InFlight = struct {
        sender: Acquire,
        pub const Values = Acquire.Values;
        pub fn Operation(comptime R: type) type {
            return struct {
                child: ex.meta.OperationOf(Acquire, Receiver),
                pub fn start(self: *@This()) void {
                    self.child.start();
                }
                pub fn cleanup(self: *@This(), continuation: anytype) void {
                    ex.cleanupOperation(&self.child, continuation);
                }
                const Receiver = struct {
                    downstream: R,
                    pub fn getEnv(_: @This()) ex.UnstoppableEnv {
                        return .{};
                    }
                    pub fn setValue(self: @This(), values: *const Values) void {
                        self.downstream.setValue(values);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.downstream.setError(err);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.downstream.setStopped();
                    }
                };
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            self.sender.connectInto(&out.child, Operation(@TypeOf(receiver)).Receiver{ .downstream = receiver });
        }
    };
    const Branches = struct { winner: ex.Just(.{}), loser: ex.Sender(InFlight) };
    const Race = ex.WhenAny(Branches);
    const Check = struct {
        context: C,
        endpoint: ex.net.Endpoint,
        pub fn call(self: @This(), result: @FieldType(Race.Values, "0")) !void {
            try t.expect(result == .winner);
            const Scoped = struct {
                pub fn call(_: @This(), _: ex.net.ListenerView(C)) ex.Just(.{}) {
                    return ex.just(.{});
                }
            };
            // Binding this abstract address would fail while the loser is open.
            _ = try ex.net.withListener(self.context, self.endpoint, .{}, Scoped{}).syncWait(.{});
        }
    };
    const branches = Branches{
        .winner = ex.just(.{}),
        .loser = ex.asSender(InFlight{ .sender = ex.net.listen(context, endpoint, .{}) }),
    };
    _ = try ex.whenAny(branches).then(Check, .{ context, endpoint }).syncWait(.{});
}

test "Unix datagram receives empty and truncated messages through io_uring" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const Socket = ex.net.DatagramSocket(C);
    const Bind = ex.net.BindDatagram(C);
    const Take = struct {
        socket: *Socket,
        pub fn call(self: @This(), ticket: @FieldType(Bind.Values, "0")) !void {
            try ticket.take(self.socket);
        }
    };
    var addresses: [2]ex.net.Endpoint = undefined;
    for (&addresses, 0..) |*address, i| {
        var name: [64]u8 = undefined;
        address.* = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name, "zigexec-dgram-{d}-{d}", .{ linux.getpid(), i }));
    }
    var from: Socket = .{};
    var to: Socket = .{};
    _ = try ex.net.bindDatagram(context, addresses[0], .{}).then(Take, .{&from}).syncWait(.{});
    defer _ = from.close().syncWait(.{}) catch unreachable;
    _ = try ex.net.bindDatagram(context, addresses[1], .{}).then(Take, .{&to}).syncWait(.{});
    defer _ = to.close().syncWait(.{}) catch unreachable;
    var buffer: [2]u8 = undefined;
    for ([_][]const u8{ "", "ok", "large" }) |bytes| {
        _ = try from.view().sendTo(bytes, addresses[1]).syncWait(.{});
        const info = (try to.view().recvFrom(&buffer).syncWait(.{})).?[0];
        try t.expectEqual(@min(bytes.len, buffer.len), info.copied_len);
        try t.expectEqual(bytes.len > buffer.len, info.truncated);
        try t.expectEqual(addresses[0], info.peer.?);
    }
}

test "connection sequence retires its accepted descriptor before publishing a handler error" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var name: [64]u8 = undefined;
    const address = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name, "zigexec-connection-sequence-{d}", .{linux.getpid()}));
    const Listener = ex.net.Listener(C);
    const Listen = ex.net.Listen(C);
    const Take = struct {
        listener: *Listener,
        pub fn call(self: @This(), ticket: @FieldType(Listen.Values, "0")) !void {
            try ticket.take(self.listener);
        }
    };
    var listener: Listener = .{};
    _ = try ex.net.listen(context, address, .{}).then(Take, .{&listener}).syncWait(.{});
    defer _ = listener.close().syncWait(.{}) catch unreachable;
    const peer = try unixConnect(address);
    defer _ = linux.close(peer);
    var accepted: i32 = -1;
    const Visit = struct {
        fd: *i32,
        pub fn call(self: @This(), item: ex.net.AcceptedView(C)) ex.JustError(.{}) {
            self.fd.* = item.stream.fd;
            return ex.justError(Empty, error.SessionFailed);
        }
    };
    try t.expectError(error.SessionFailed, listener.view().connections().transformEach(ex.upstream().letValue(Visit, .{ .fd = &accepted })).ignoreAllValues().syncWait(.{}));
    try t.expect(accepted >= 0);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(accepted, linux.F.GETFD, 0)));
}
