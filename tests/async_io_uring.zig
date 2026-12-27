const std = @import("std");
const ex = @import("zigexec");
const linux = std.os.linux;
const t = std.testing;

fn onEof(err: anyerror) !void {
    if (err != error.EndOfStream) return err;
}

const C = *ex.IoUring;
const Empty = ex.Values(.{});

const inline_scheduler: ex.InlineScheduler = .{};

const Terminal = struct {
    loop: ex.RunLoop = .{},
    token: ex.StopToken = .{},
    error_result: ?anyerror = null,
    stopped: bool = false,

    pub fn getEnv(self: *@This()) ex.Env {
        return .{
            .allocator = t.allocator,
            .stop_token = self.token,
            .start_scheduler = ex.StartScheduler.init(&inline_scheduler),
        };
    }
    pub fn setValue(self: *@This(), result: anyerror!*const Empty) void {
        _ = result catch |err| {
            self.error_result = err;
            self.loop.finish();
            return;
        };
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

test "acceptPending + spawn + CountingScope bounds sessions and cancellation leaves another service alive" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 4 });
    defer context.deinit();
    const format = ex.net.framing.byteStream(.{});
    const P = @TypeOf(ex.net.preconnection(.{}, format));
    const Stream = P.ConnectionView(C);
    const Pool = ex.IoUring.ProvidedBufferPool;
    var pool = try Pool.init(t.allocator, context, 9, 2, true);
    defer pool.deinit();

    const Service = struct {
        sessions: ex.CountingScope = .{},
        permits: ex.sync.Semaphore,
        count: *std.atomic.Value(usize),
        pool: ?*Pool = null,

        const Self = @This();
        fn reply(stream: Stream, item: Stream.Borrowed) !Stream.Send {
            const frame = item.frame() orelse return error.EndOfStream;
            return stream.send(frame.payload, .{});
        }
        fn handle(count: *std.atomic.Value(usize), stream: Stream) Stream.Receive.LetValue(reply, .{Stream}).Repeat.UponError(onEof, .{}) {
            _ = count.fetchAdd(1, .release);
            return stream.receive(.{}).letValue(reply, .{stream}).repeat().uponError(onEof, .{});
        }
        fn printError(err: anyerror) void {
            std.debug.print("session error: {s}\n", .{@errorName(err)});
        }
        const Listener = P.ListenerView(C);
        const PermitTicket = ex.sync.Semaphore.PermitTicket;

        fn admit(self: *Self, listener: Listener) ex.sync.Semaphore.AcquirePermit.LetValue(acceptOne, .{ *Self, Listener }) {
            return self.permits.acquirePermit().letValue(acceptOne, .{ self, listener });
        }
        fn acceptOne(self: *Self, listener: Listener, permit: PermitTicket) Listener.AcceptPending.Then(spawnOne, .{ *Self, PermitTicket }) {
            return listener.acceptPending().then(spawnOne, .{ self, permit });
        }
        fn spawnOne(self: *Self, permit_ticket: PermitTicket, ticket: Listener.PendingTicket) !void {
            var permit = try permit_ticket.take();
            errdefer permit.release();
            var pending = try ticket.take();
            errdefer pending.deinit();
            if (self.pool) |p| pending.setReceivePool(p);
            const session = permit.hold()
                .letValue(pending.open(), .{})
                .letValue(handle, .{self.count})
                .uponError(printError, .{});
            try ex.spawn(session, self.sessions.getToken(), .{ .allocator = t.allocator });
        }
        fn swallowJoinStopped() void {}
        fn closeAndJoin(self: *Self) ex.CountingScope.Join {
            self.sessions.close();
            return self.sessions.join();
        }
        fn cancelAndJoinError(self: *Self, err: anyerror) ex.CountingScope.Join
            .UponStopped(swallowJoinStopped, .{})
            .LetValue(ex.JustError(.{}), .{}) {
            self.sessions.close();
            self.sessions.requestStop();
            return self.sessions.join()
                .uponStopped(swallowJoinStopped, .{})
                .letValue(ex.justError(ex.Values(.{}), err), .{});
        }
        fn cancelAndJoinStopped(self: *Self) ex.CountingScope.Join
            .LetValue(ex.JustStopped(.{}), .{}) {
            self.sessions.close();
            self.sessions.requestStop();
            return self.sessions.join().letValue(ex.justStopped(ex.Values(.{})), .{});
        }
    };

    var first_count: std.atomic.Value(usize) = .init(0);
    var second_count: std.atomic.Value(usize) = .init(0);
    var svc_a: Service = .{ .permits = try ex.sync.Semaphore.init(1, 1), .count = &first_count, .pool = &pool };
    defer svc_a.sessions.deinit();
    var svc_b: Service = .{ .permits = try ex.sync.Semaphore.init(2, 2), .count = &second_count };
    defer svc_b.sessions.deinit();

    var stop_first: ex.StopSource = .{};
    defer stop_first.deinit();
    var stop_second: ex.StopSource = .{};
    defer stop_second.deinit();
    var first: Terminal = .{ .token = stop_first.token() };
    var second: Terminal = .{ .token = stop_second.token() };
    var name_buffer: [2][64]u8 = undefined;
    const a = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name_buffer[0], "zigexec-serve-a-{d}", .{linux.getpid()}));
    const b = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name_buffer[1], "zigexec-serve-b-{d}", .{linux.getpid()}));
    var left = ex.net.preconnection(.{ .local = a, .security = .plaintext }, format)
        .listen(context, .{})
        .letValue(Service.admit, .{&svc_a})
        .repeat()
        .letValue(Service.closeAndJoin, .{&svc_a})
        .letError(Service.cancelAndJoinError, .{&svc_a})
        .letStopped(Service.cancelAndJoinStopped, .{&svc_a})
        .retire();
    var right = ex.net.preconnection(.{ .local = b, .security = .plaintext }, format)
        .listen(context, .{})
        .letValue(Service.admit, .{&svc_b})
        .repeat()
        .letValue(Service.closeAndJoin, .{&svc_b})
        .letError(Service.cancelAndJoinError, .{&svc_b})
        .letStopped(Service.cancelAndJoinStopped, .{&svc_b})
        .retire();
    var left_op: ex.Connection(@TypeOf(left), *Terminal) = undefined;
    var right_op: ex.Connection(@TypeOf(right), *Terminal) = undefined;
    ex.connectInto(&left_op, &left, &first);
    left_op.start();
    defer {
        _ = stop_first.requestStop();
        first.loop.run();
    }
    ex.connectInto(&right_op, &right, &second);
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

test "multishot retires a borrowed item off reactor and close waits for retirement" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 4 });
    defer context.deinit();
    const Worker = ex.ThreadPool;
    const pool_worker = try Worker.init(t.allocator, 1);
    defer pool_worker.deinit();
    const BufferPool = ex.IoUring.ProvidedBufferPool;
    var pool = try BufferPool.init(t.allocator, context, 6, 2, true);
    defer pool.deinit();

    var sockets: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)));
    defer _ = linux.close(sockets[1]);
    const P = @TypeOf(ex.net.preconnection(.{}, ex.net.framing.byteStream(.{})));
    const Stream = P.ConnectionView(C);
    var owner: P.Connection(C) = .{};
    try owner.adopt(context, sockets[0], ex.net.framing.byteStream(.{}), t.allocator);
    owner.setReceivePool(&pool);
    var gate = try ex.sync.Semaphore.init(0, 1);
    var entered: ex.RunLoop = .{};
    const Handler = struct {
        entered: *ex.RunLoop,
        gate: *ex.sync.Semaphore,
        worker: Worker.Scheduler,
        const Work = struct {
            item: Stream.Borrowed,
            entered: *ex.RunLoop,
            gate: *ex.sync.Semaphore,
            pub fn call(self: @This()) !void {
                self.entered.finish();
                _ = try self.gate.acquire().syncWait(.{});
                try t.expectEqualStrings("chunk", self.item.fragment.payload);
            }
        };
        const Body = ex.Just(.{}).Then(Work, .{});
        pub fn call(self: @This(), item: Stream.Borrowed) ex.StartsOn(Worker.Scheduler, Body) {
            return ex.startsOn(self.worker, ex.just(.{}).then(Work, .{ item, self.entered, self.gate }));
        }
    };
    var pipeline = owner.view().receive(.{}).letValue(Handler, .{ .entered = &entered, .gate = &gate, .worker = pool_worker.getScheduler() }).repeat();
    var done: Terminal = .{};
    var op: ex.Connection(@TypeOf(pipeline), *Terminal) = undefined;
    ex.connectInto(&op, &pipeline, &done);
    op.start();
    try t.expectEqual(5, linux.write(sockets[1], "chunk", 5));
    entered.run();
    var closed: Terminal = .{};
    var close = owner.close();
    var close_op: ex.Connection(@TypeOf(close), *Terminal) = undefined;
    ex.connectInto(&close_op, &close, &closed);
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
    var listener: P.Listener(C) = .{};
    var owner: P.Connection(C) = .{};
    _ = try pc.listenInto(context, &listener, .{}).syncWait(.{});
    var accept = listener.view().acceptInto(&owner);
    var terminal: Terminal = .{};
    var operation: ex.Connection(@TypeOf(accept), *Terminal) = undefined;
    ex.connectInto(&operation, &accept, &terminal);
    operation.start();
    try t.expectError(error.ResourceBusy, listener.view().acceptInto(&owner).syncWait(.{}));
    _ = try listener.close().syncWait(.{});
    terminal.loop.run();
    try t.expect(terminal.stopped);
    try t.expectError(error.ResourceClosed, owner.close().syncWait(.{}));
}

test "a queued consumer's early success retires the next socket receive" {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 8 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)));
    defer _ = linux.close(sockets[1]);

    const format = ex.net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 64 });
    const Owner = @TypeOf(ex.net.preconnection(.{}, format)).Connection(C);
    const Stream = Owner.View;
    var owner: Owner = .{};
    try owner.adopt(context, sockets[0], format, t.allocator);
    defer _ = owner.close().syncWait(.{}) catch unreachable;
    var queue = try ex.sync.Channel(Stream.OwnedMessage).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();

    var gate = try ex.sync.Semaphore.init(0, 1);
    var entered: ex.RunLoop = .{};
    const Pause = struct {
        entered: *ex.RunLoop,
        gate: *ex.sync.Semaphore,
        const Check = struct {
            item: *Stream.OwnedMessage,
            pub fn call(self: @This()) !void {
                try t.expectEqualStrings("A", self.item.frame.payload);
            }
        };
        pub fn call(self: @This(), item: *Stream.OwnedMessage) ex.sync.Semaphore.Acquire.Then(Check, .{}) {
            self.entered.finish();
            return self.gate.acquire().then(Check, .{item});
        }
    };
    const Pending = struct {
        context: *ex.IoUring,
        pub fn call(self: @This()) usize {
            return self.context.active_count;
        }
    };

    const Transfer = struct {
        const Owned = Stream.OwnedMessage;
        const Queue = *ex.sync.Channel(Owned);
        fn send(q: Queue, borrow: Owned.Borrow) ex.sync.Channel(Owned).SendOwned {
            return q.sendOwned(borrow.item);
        }
        fn receive(q: Queue, item: Stream.Borrowed) !Owned.Hold.LetValue(send, .{Queue}) {
            const owned = try Owned.init(t.allocator, item.frame() orelse return error.EndOfStream);
            return owned.hold().letValue(send, .{q});
        }
        fn pause(p: Pause, borrow: Owned.Borrow) ex.sync.Semaphore.Acquire.Then(Pause.Check, .{}) {
            return p.call(borrow.item);
        }
        fn run(p: Pause, item: ?Owned) Owned.Hold.LetValue(pause, .{Pause}) {
            return item.?.hold().letValue(pause, .{p});
        }
    };
    const read = owner.view().receive(.{}).letValue(Transfer.receive, .{&queue}).repeat().uponError(onEof, .{});
    const write = queue.receive().letValue(Transfer.run, .{Pause{ .entered = &entered, .gate = &gate }});
    var joined = ex.finishWith(read, write);
    var done: Terminal = .{};
    var operation: ex.Connection(@TypeOf(joined), *Terminal) = undefined;
    ex.connectInto(&operation, &joined, &done);

    try t.expectEqual(@as(usize, 2), linux.write(sockets[1], "\x01A", 2));
    operation.start();
    entered.run();
    const pending = try context.getScheduler().schedule().then(Pending, .{context}).syncWait(.{});
    try gate.release();
    done.loop.run();
    if (done.error_result) |err| return err;
    try t.expect(!done.stopped);
    try t.expectEqual(1, pending.?[0]);
    try t.expectEqual(0, (try context.getScheduler().schedule().then(Pending, .{context}).syncWait(.{})).?[0]);

    try t.expectEqual(@as(usize, 2), linux.write(sockets[1], "\x01B", 2));
    var bytes: [1]u8 = undefined;
    const msg = (try owner.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("B", msg.payload);
}
