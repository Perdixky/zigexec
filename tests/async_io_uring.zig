const std = @import("std");
const ex = @import("zigexec");
const cleanup = ex.execution.cleanup;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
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
    token: tokens.StopToken = .{},
    error_result: ?anyerror = null,
    stopped: bool = false,

    pub fn getEnv(self: *@This()) ex.protocol.environment.Env {
        return .{
            .allocator = t.allocator,
            .stop_token = self.token,
            .start_scheduler = ex.StartScheduler.init(&inline_scheduler),
        };
    }
    pub fn setValue(self: *@This(), result: anyerror!Empty) void {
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

fn echoRound(context: C, fd: i32) !void {
    try t.expectEqual(1, linux.write(fd, "x", 1));
    // Drive both services while waiting for the client reply.
    var result: [1]u8 = undefined;
    const reply = ex.io.recvExact(context, fd, &result);
    _ = try ex.time.withTimeout(context, reply, 3 * std.time.ns_per_s).syncWait(.{});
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
        const Reply = struct {
            stream: Stream,
            lease: ex.net.BufferLease = undefined,
            pub fn call(self: *@This(), item: Stream.OwnedReceive) !cleanup.OnDeinit(ex.net.BufferLease.release).LetValue(Stream.Send, .{}) {
                self.lease = item.lease;
                errdefer self.lease.release();
                const frame = item.event.frame() orelse return error.EndOfStream;
                return cleanup.onDeinit(&self.lease, ex.net.BufferLease.release).letValue(self.stream.send(frame.payload, .{}), .{});
            }
        };
        const Session = struct {
            count: *std.atomic.Value(usize),
            handle: Handle = undefined,
            const Handle = ex.protocol.sender.ValueOf(P.Initiate(C));
            const Body = Stream.Receive.LetValue(Reply, .{}).Repeat.UponError(onEof, .{});
            pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Body, .{}) {
                self.handle = handle;
                const stream = self.handle.view();
                _ = self.count.fetchAdd(1, .release);
                const body = stream.receive(.{}).letValue(Reply, .{ .stream = stream }).repeat().uponError(onEof, .{});
                return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(body, .{});
            }
        };
        fn printError(err: anyerror) void {
            std.debug.print("session error: {s}\n", .{@errorName(err)});
        }
        const Listener = P.ListenerView(C);
        const Admit = struct {
            service: *Self,
            handle: Handle = undefined,
            const Handle = ex.protocol.sender.ValueOf(P.Listen(C));
            const Body = ex.Sequence(.{ ex.sync.Semaphore.AcquirePermit, Listener.AcceptPending }).Then(spawnOne, .{*Self});
            pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Body, .{}) {
                self.handle = handle;
                const body = ex.sequence(.{ self.service.permits.acquirePermit(), self.handle.view().acceptPending() })
                    .then(spawnOne, .{self.service});
                return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(body, .{});
            }
        };
        fn spawnOne(self: *Self, permit: ex.sync.Semaphore.Permit, accepted: Listener.Pending) !void {
            var pending = accepted;
            if (self.pool) |p| pending.setReceivePool(p);
            var session = permit.hold()
                .letValue(pending.move().open().letValue(Session, .{ .count = self.count }), .{})
                .uponError(printError, .{});
            errdefer cleanup.discardSender(&session);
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

    var stop_first: tokens.StopSource = .{};
    defer stop_first.deinit();
    var stop_second: tokens.StopSource = .{};
    defer stop_second.deinit();
    var first: Terminal = .{ .token = stop_first.token() };
    var second: Terminal = .{ .token = stop_second.token() };
    var name_buffer: [2][64]u8 = undefined;
    const a = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name_buffer[0], "zigexec-serve-a-{d}", .{linux.getpid()}));
    const b = try ex.net.Endpoint.unixAbstract(try std.fmt.bufPrint(&name_buffer[1], "zigexec-serve-b-{d}", .{linux.getpid()}));
    var left = ex.net.preconnection(.{ .local = a, .security = .plaintext }, format)
        .listen(context, .{})
        .letValue(Service.Admit, .{ .service = &svc_a })
        .repeat()
        .letValue(Service.closeAndJoin, .{&svc_a})
        .letError(Service.cancelAndJoinError, .{&svc_a})
        .letStopped(Service.cancelAndJoinStopped, .{&svc_a})
        .retire();
    var right = ex.net.preconnection(.{ .local = b, .security = .plaintext }, format)
        .listen(context, .{})
        .letValue(Service.Admit, .{ .service = &svc_b })
        .repeat()
        .letValue(Service.closeAndJoin, .{&svc_b})
        .letError(Service.cancelAndJoinError, .{&svc_b})
        .letStopped(Service.cancelAndJoinStopped, .{&svc_b})
        .retire();
    var left_op: connections.Connection(@TypeOf(left), *Terminal) = undefined;
    var right_op: connections.Connection(@TypeOf(right), *Terminal) = undefined;
    connections.connectInto(&left_op, &left, &first);
    left_op.start();
    defer {
        _ = stop_first.requestStop();
        first.loop.run();
    }
    connections.connectInto(&right_op, &right, &second);
    right_op.start();
    defer {
        _ = stop_second.requestStop();
        second.loop.run();
    }
    const one = try unixConnect(a.address);
    defer _ = linux.close(one);
    try echoRound(context, one);
    const queued = try unixConnect(a.address);
    defer _ = linux.close(queued);
    try t.expectEqual(1, first_count.load(.acquire));
    const other = try unixConnect(b.address);
    defer _ = linux.close(other);
    try echoRound(context, other);
    _ = linux.shutdown(one, linux.SHUT.WR);
    try echoRound(context, queued);
    try t.expectEqual(2, first_count.load(.acquire));
    _ = stop_first.requestStop();
    first.loop.run();
    if (first.error_result) |err| return err;
    try t.expect(first.stopped);
    try echoRound(context, other);
    _ = stop_second.requestStop();
    second.loop.run();
    if (second.error_result) |err| return err;
    try t.expect(second.stopped);
}

test "multishot retires an owned frame off reactor and close waits for retirement" {
    for ([_]u16{ 0, 1 }) |capacity| try checkMultishotClose(capacity);
}

fn checkMultishotClose(capacity: u16) !void {
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 4, .fixed_files = capacity });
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
        lease: ex.net.BufferLease = undefined,
        const Work = struct {
            payload: []const u8,
            entered: *ex.RunLoop,
            gate: *ex.sync.Semaphore,
            pub fn call(self: @This()) !void {
                self.entered.finish();
                _ = try self.gate.acquire().syncWait(.{});
                try t.expectEqualStrings("chunk", self.payload);
            }
        };
        const Body = ex.Just(.{}).Then(Work, .{});
        pub fn call(self: *@This(), item: Stream.OwnedReceive) cleanup.OnDeinit(ex.net.BufferLease.release).LetValue(ex.StartsOn(Worker.Scheduler, Body), .{}) {
            self.lease = item.lease;
            const work = ex.startsOn(self.worker, ex.just(.{}).then(Work, .{ item.event.fragment.payload, self.entered, self.gate }));
            return cleanup.onDeinit(&self.lease, ex.net.BufferLease.release).letValue(work, .{});
        }
    };
    var pipeline = owner.view().receive(.{}).letValue(Handler, .{ .entered = &entered, .gate = &gate, .worker = pool_worker.getScheduler() }).repeat();
    var done: Terminal = .{};
    var op: connections.Connection(@TypeOf(pipeline), *Terminal) = undefined;
    connections.connectInto(&op, &pipeline, &done);
    op.start();
    try t.expectEqual(5, linux.write(sockets[1], "chunk", 5));
    entered.run();
    var closed: Terminal = .{};
    var close = owner.close();
    var close_op: connections.Connection(@TypeOf(close), *Terminal) = undefined;
    connections.connectInto(&close_op, &close, &closed);
    close_op.start();
    try t.expectEqual(capacity != 0, owner.slot.registration != null);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(sockets[0], linux.F.GETFD, 0)));
    try gate.release();
    done.loop.run();
    closed.loop.run();
    if (done.error_result) |err| return err;
    if (closed.error_result) |err| return err;
    try t.expect(done.stopped);
    try t.expectEqual(@as(usize, capacity), context.fixed_files.available);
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
    for ([_]u16{ 0, 1 }) |capacity| try checkListenerClose(capacity);
}

fn checkListenerClose(capacity: u16) !void {
    const context = try ex.IoUring.init(t.allocator, .{ .fixed_files = capacity });
    defer context.deinit();
    const pc = ex.net.preconnection(.{ .local = ex.net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, ex.net.framing.byteStream(.{}));
    const P = @TypeOf(pc);
    var listener: P.Listener(C) = .{};
    var owner: P.Connection(C) = .{};
    _ = try pc.listenInto(context, &listener, .{}).syncWait(.{});
    var accept = listener.view().acceptInto(&owner);
    var terminal: Terminal = .{};
    var operation: connections.Connection(@TypeOf(accept), *Terminal) = undefined;
    connections.connectInto(&operation, &accept, &terminal);
    operation.start();
    try t.expectError(error.ResourceBusy, listener.view().acceptInto(&owner).syncWait(.{}));
    try t.expectEqual(capacity != 0, listener.slot.registration != null);
    _ = try listener.close().syncWait(.{});
    terminal.loop.run();
    try t.expect(terminal.stopped);
    try t.expectEqual(@as(usize, capacity), context.fixed_files.available);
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
    var queue = try ex.sync.Channel(Stream.OwnedReceive).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();

    var gate = try ex.sync.Semaphore.init(0, 1);
    var entered: ex.RunLoop = .{};
    const Pause = struct {
        entered: *ex.RunLoop,
        gate: *ex.sync.Semaphore,
        const Check = struct {
            item: *Stream.OwnedReceive,
            pub fn call(self: @This()) !void {
                try t.expectEqualStrings("A", self.item.frame().?.payload);
            }
        };
        pub fn call(self: @This(), item: *Stream.OwnedReceive) ex.sync.Semaphore.Acquire.Then(Check, .{}) {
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
        channel: *ex.sync.Channel(Owned),
        item: Owned = undefined,
        const Owned = Stream.OwnedReceive;
        pub fn call(self: *@This(), input: Owned) !cleanup.OnDeinit(Owned.deinit).LetValue(ex.sync.Channel(Owned).SendOwned, .{}) {
            self.item = input;
            errdefer self.item.deinit();
            if (self.item.event == .eof) return error.EndOfStream;
            return cleanup.onDeinit(&self.item, Owned.deinit).letValue(self.channel.sendOwned(&self.item), .{});
        }
    };
    const Consume = struct {
        pause: Pause,
        item: Stream.OwnedReceive = undefined,
        const Work = ex.sync.Semaphore.Acquire.Then(Pause.Check, .{});
        pub fn call(self: *@This(), input: ?Stream.OwnedReceive) cleanup.OnDeinit(Stream.OwnedReceive.deinit).LetValue(Work, .{}) {
            self.item = input.?;
            return cleanup.onDeinit(&self.item, Stream.OwnedReceive.deinit).letValue(self.pause.call(&self.item), .{});
        }
    };
    const read = owner.view().receive(.{}).letValue(Transfer, .{ .channel = &queue }).repeat().uponError(onEof, .{});
    const write = queue.receive().letValue(Consume, .{ .pause = Pause{ .entered = &entered, .gate = &gate } });
    var joined = ex.finishWith(read, write);
    var done: Terminal = .{};
    var operation: connections.Connection(@TypeOf(joined), *Terminal) = undefined;
    connections.connectInto(&operation, &joined, &done);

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
