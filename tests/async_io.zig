const std = @import("std");
const ex = @import("zigexec");
const cleanup = ex.execution.cleanup;
const completions = ex.protocol.completion;
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const linux = std.os.linux;
const t = std.testing;

const Backend = struct {
    pub const withTimeout = ex.time.withTimeout;
    closes: usize = 0,
    pub const Request = @import("io.zig").Backend.Request;
    pub fn cancel(_: *@This(), request: *Request) void {
        request.canceled = true;
    }
    pub fn submit(self: *@This(), request: *Request) void {
        if (request.canceled) return request.complete(request.context, .stopped);
        const result = switch (request.description) {
            .nop, .sleep, .sleep_until => 0,
            .open_at => |a| linux.openat(a.dir, a.path, @bitCast(a.flags), a.mode),
            .close => |fd| a: {
                self.closes += 1;
                break :a linux.close(fd);
            },
            .fsync => |fd| linux.fsync(fd),
            .read => |a| if (a.offset == ex.io.current_offset)
                linux.read(a.fd, a.buffer.ptr, a.buffer.len)
            else
                linux.pread(a.fd, a.buffer.ptr, a.buffer.len, @intCast(a.offset)),
            .write => |a| if (a.offset == ex.io.current_offset)
                linux.write(a.fd, a.buffer.ptr, a.buffer.len)
            else
                linux.pwrite(a.fd, a.buffer.ptr, a.buffer.len, @intCast(a.offset)),
            .recv => |a| linux.recvfrom(a.fd, a.buffer.ptr, a.buffer.len, a.flags, null, null),
            .send => |a| linux.sendto(a.fd, a.buffer.ptr, a.buffer.len, a.flags | linux.MSG.NOSIGNAL, null, 0),
            .accept => |a| linux.accept4(a.fd, null, null, a.flags),
            .connect => |a| linux.connect(a.fd, a.address, a.length),
            .accept_peer => |a| linux.accept4(a.fd, a.address, a.length, a.flags),
            .recvmsg => |a| linux.recvmsg(a.fd, a.msg, 0),
            .sendmsg => |a| linux.sendmsg(a.fd, a.msg, linux.MSG.NOSIGNAL),
            .shutdown => |a| linux.shutdown(a.fd, @intCast(a.how)),
            .statx => |a| linux.statx(a.dir, a.path, a.flags, @bitCast(a.mask), a.output),
            .rename_at => |a| linux.renameat2(a.from_dir, a.from, a.to_dir, a.to, @bitCast(a.flags)),
            .unlink_at => |a| linux.unlinkat(a.dir, a.path, a.flags),
            .poll => return request.complete(request.context, .{ .value = linux.POLL.IN }),
        };
        request.complete(request.context, switch (linux.errno(result)) {
            .SUCCESS => .{ .value = result },
            .NOENT => .{ .err = error.FileNotFound },
            else => .{ .err = error.UnexpectedTestIoError },
        });
    }
};

fn Take(comptime Ticket: type, comptime Owner: type) type {
    return struct {
        owner: *Owner,
        pub fn call(self: @This(), input: Ticket) !void {
            var ticket = input;
            defer ticket.deinit();
            try ticket.take(self.owner);
            try t.expectError(error.ResourceAlreadyTaken, ticket.take(self.owner));
        }
    };
}

const C = *Backend;
const FileHandle = ex.protocol.sender.ValueOf(ex.fs.Open(C));
const DirHandle = ex.protocol.sender.ValueOf(ex.fs.OpenDir(C));
const Pipe = ex.io.pipe.Open(C).Values;
const Read = @FieldType(Pipe, "0");
const WriteEnd = @FieldType(Pipe, "1");
const Env = .{ .allocator = t.allocator };

fn requireLoopback() !void {
    const fd = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    switch (linux.errno(fd)) {
        .ACCES, .PERM => return error.SkipZigTest,
        .SUCCESS => {},
        else => return error.SocketUnavailable,
    }
    defer _ = linux.close(@intCast(fd));
    var address = try (try ex.net.Address.parse("127.0.0.1", 0)).encode();
    switch (linux.errno(linux.bind(@intCast(fd), address.ptr(), address.len))) {
        .ACCES, .PERM => return error.SkipZigTest,
        .SUCCESS => {},
        else => return error.BindUnavailable,
    }
}

test "preconnection stream owners exchange bytes over IPv4, IPv6 and Unix" {
    try requireLoopback();
    var backend: Backend = .{};
    var name: [64]u8 = undefined;
    const unique_path = try std.fmt.bufPrint(&name, "zigexec-async-test-{d}", .{linux.getpid()});
    const addresses = [_]ex.net.Endpoint{
        ex.net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0),
        try ex.net.Endpoint.parse("::1", 0),
        try ex.net.Endpoint.unixAbstract(unique_path),
    };
    const format = ex.net.framing.byteStream(.{});
    for (addresses) |initial| {
        const pc = ex.net.preconnection(.{ .local = initial, .security = .plaintext }, format);
        const P = @TypeOf(pc);
        var listener: P.Listener(C) = .{};
        var client: P.Connection(C) = .{};
        var server: P.Connection(C) = .{};
        _ = try pc.listenInto(&backend, &listener, .{}).syncWait(Env);
        errdefer _ = listener.close().syncWait(.{}) catch {};
        const endpoint = try listener.localEndpoint();
        const dial = ex.net.preconnection(.{ .remote = .{ .address = endpoint }, .security = .plaintext }, format);
        _ = try dial.initiateInto(&backend, &client, .{}).syncWait(Env);
        errdefer _ = client.close().syncWait(.{}) catch {};
        _ = try listener.view().acceptInto(&server).syncWait(Env);
        errdefer _ = server.close().syncWait(.{}) catch {};
        _ = try client.view().send("abc", .{}).syncWait(.{});
        _ = try client.view().shutdownWrite().syncWait(.{});
        var received: [3]u8 = undefined;
        const first = (try server.view().receiveInto(&received, .{}).syncWait(.{})).?[0];
        try t.expectEqualStrings("abc", first.fragment.payload);
        try t.expectEqual(P.ConnectionView(C).Received.eof, (try server.view().receiveInto(&received, .{}).syncWait(.{})).?[0]);
        const stale = server.view();
        _ = try server.close().syncWait(.{});
        try t.expectError(error.ResourceClosed, stale.receiveInto(&received, .{}).syncWait(.{}));
        _ = try client.close().syncWait(.{});
        _ = try listener.close().syncWait(.{});
    }
}

test "resource-owning files, directories, pipes, and retire compose as pure S/R chains" {
    var backend: Backend = .{};
    var worker = try ex.io.Worker.init(t.allocator, 1, 4);
    defer worker.deinit();
    const path = ".zigexec-async-test";
    const fd = linux.openat(ex.fs.cwd, path, .{ .CREAT = true, .EXCL = true, .CLOEXEC = true, .ACCMODE = .RDWR }, 0o600);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    _ = linux.close(@intCast(fd));
    defer {
        _ = linux.unlinkat(ex.fs.cwd, path, 0);
        _ = linux.unlinkat(ex.fs.cwd, path ++ ".renamed", 0);
    }
    const dir: ex.fs.DirView(C) = .{ .context = &backend, .fd = ex.fs.cwd };
    const Write = struct {
        file: FileHandle = undefined,
        pub fn call(self: *@This(), file: FileHandle) cleanup.OnDeinit(FileHandle.closeAsync).LetValue(ex.fs.FileView(C).WriteAll, .{}) {
            self.file = file;
            return cleanup.onDeinit(&self.file, FileHandle.closeAsync).letValue(file.view().writeAllAt("payload", 0), .{});
        }
    };
    const written = (try ex.fs.open(&backend, dir, path, .{ .flags = .{ .ACCMODE = .WRONLY } })
        .letValue(Write, .{})
        .retire()
        .syncWait(Env)).?[0];
    try t.expectEqual(7, written);
    try t.expectEqual(1, backend.closes);

    _ = try dir.renameAt(path, dir, path ++ ".renamed", 0).syncWait(.{});
    const info = (try dir.statAt(path ++ ".renamed", .{}).syncWait(.{})).?[0];
    try t.expectEqual(7, info.size);
    var found = false;
    var scratch: [280]u8 = undefined;
    const Scan = struct {
        found: *bool,
        options: ex.fs.EntriesOptions,
        cursor: ex.fs.Directory(C) = undefined,
        dir: DirHandle = undefined,
        fn visit(found_it: *bool, item: ?ex.fs.Entry) bool {
            const entry = item orelse return true;
            if (std.mem.eql(u8, entry.name, path ++ ".renamed")) found_it.* = true;
            return false;
        }
        const Body = ex.fs.Directory(C).NextEntry.Then(visit, .{*bool}).RepeatUntil;
        pub fn call(self: *@This(), input: DirHandle) cleanup.OnDeinit(DirHandle.closeAsync).LetValue(Body, .{}) {
            self.dir = input;
            self.cursor = self.dir.view().entries(self.options);
            const scan = self.cursor.next().then(visit, .{self.found}).repeatUntil();
            return cleanup.onDeinit(&self.dir, DirHandle.closeAsync).letValue(scan, .{});
        }
    };
    _ = try ex.fs.openDir(&backend, dir, ".")
        .letValue(Scan, .{ .found = &found, .options = ex.fs.EntriesOptions{ .worker = &worker, .scratch = &scratch } })
        .retire()
        .syncWait(Env);
    try t.expect(found);
    try t.expectEqual(2, backend.closes);
    _ = try dir.unlinkAt(path ++ ".renamed", 0).syncWait(.{});

    // Compose two pipes opened in parallel via whenAll with automatic async cleanup.
    const PipeTransfer = struct {
        scratch: []u8,
        output: *[6]u8,
        ends: struct { Read, WriteEnd, Read, WriteEnd } = undefined,
        const Body = ex.io.pipe.WriteView(C).WriteAll
            .LetValue(ex.io.pipe.WriteView(C).Close, .{})
            .LetValue(ex.io.pipe.ReadView(C).Readable, .{})
            .LetValue(ex.io.Copy(ex.io.pipe.ReadView(C), ex.io.pipe.WriteView(C)), .{})
            .LetValue(ex.io.Copy(ex.io.pipe.ReadView(C), ex.io.pipe.WriteView(C)), .{})
            .LetValue(ex.io.pipe.ReadView(C).ReadExact, .{});
        const Close = cleanup.OnDeinit(Read.closeAsync).LetValue(cleanup.OnDeinit(WriteEnd.closeAsync), .{});
        fn close(read: *Read, write: *WriteEnd) Close {
            return cleanup.onDeinit(read, Read.closeAsync).letValue(cleanup.onDeinit(write, WriteEnd.closeAsync), .{});
        }
        pub fn call(self: *@This(), r: Read, w: WriteEnd, out_r: Read, out_w: WriteEnd) Close.LetValue(Close, .{}).LetValue(Body, .{}) {
            self.ends = .{ r, w, out_r, out_w };
            const read = r.view();
            const write = w.view();
            const out_write = out_w.view();
            const out_read = out_r.view();
            const body = write.writeAll("abcdef")
                .letValue(write.close(), .{})
                .letValue(read.readable(), .{})
                .letValue(ex.io.copy(read, out_write, self.scratch[0..3], .{ .max_bytes = 4 }), .{})
                .letValue(ex.io.copy(read, out_write, self.scratch[0..3], .{}), .{})
                .letValue(out_read.readExact(self.output), .{});
            return close(&self.ends[0], &self.ends[1]).letValue(close(&self.ends[2], &self.ends[3]), .{}).letValue(body, .{});
        }
    };
    var bytes: [6]u8 = undefined;
    const copied = (try ex.whenAll(.{ ex.io.pipe.open(&backend, .{}), ex.io.pipe.open(&backend, .{}) })
        .letValue(PipeTransfer, .{ .scratch = &scratch, .output = &bytes })
        .retire()
        .syncWait(Env)).?[0];
    try t.expectEqual(6, copied);
    try t.expectEqualStrings("abcdef", &bytes);
    // 2 earlier (file + dir) + 4 pipe fds (1 explicit write.close + 3 cleanup closes).
    try t.expectEqual(6, backend.closes);

    // Verify retire() runs resource cleanup BEFORE the next stage starts.
    const VerifyClosed = struct {
        backend: *Backend,
        expected: usize,
        pub fn call(self: @This(), _: u8) !void {
            try t.expectEqual(self.expected, self.backend.closes);
        }
    };
    const ReturnByte = struct {
        file: FileHandle = undefined,
        pub fn call(self: *@This(), file: FileHandle) cleanup.OnDeinit(FileHandle.closeAsync).LetValue(ex.Just(.{u8}), .{}) {
            self.file = file;
            return cleanup.onDeinit(&self.file, FileHandle.closeAsync).letValue(ex.just(@as(u8, 9)), .{});
        }
    };
    _ = try ex.fs.open(&backend, dir, "/dev/null", .{})
        .letValue(ReturnByte, .{})
        .retire()
        .then(VerifyClosed, .{ &backend, 7 })
        .syncWait(Env);
    try t.expectEqual(7, backend.closes);

    // Missing allocator fails explicitly instead of falling back to page_allocator.
    try t.expectError(error.MissingAllocator, ex.sync.channel(u8, .{ .capacity = 1 }).syncWait(.{}));
}

test "timeout checks the deadline before starting the target and ticks retire on handler error" {
    var backend: Backend = .{};
    var touched = false;
    const Mark = struct {
        touched: *bool,
        pub fn call(self: @This()) void {
            self.touched.* = true;
        }
    };
    const target = ex.just(.{}).then(Mark, .{&touched});
    try t.expectError(error.TimedOut, target.withTimeout(&backend, 0).syncWait(.{}));
    try t.expect(!touched);
    _ = try target.withTimeout(&backend, std.time.ns_per_s).syncWait(.{});
    try t.expect(touched);
    const Handle = struct {
        pub fn call(_: @This(), _: ex.time.Tick) ex.JustError(.{}) {
            return ex.justError(ex.Values(.{}), error.TickHandled);
        }
    };
    var timer = ex.time.timer(&backend, 0);
    try t.expectError(error.InvalidPeriod, timer.next().syncWait(.{}));
    timer = ex.time.timer(&backend, 1000);
    try t.expectError(error.TickHandled, timer.next().letValue(Handle, .{}).syncWait(.{}));
}

test "channel close drains buffered zero values and a canceled semaphore wait consumes no permit" {
    var queue = try ex.sync.Channel(u32).init(t.allocator, 2);
    defer queue.deinit();
    _ = try queue.send(0).syncWait(.{});
    _ = try queue.send(7).syncWait(.{});
    queue.close();
    try t.expectError(error.ChannelClosed, queue.send(9).syncWait(.{}));
    try t.expectEqual(@as(?u32, 0), (try queue.receive().syncWait(.{})).?[0]);
    try t.expectEqual(@as(?u32, 7), (try queue.receive().syncWait(.{})).?[0]);
    try t.expectEqual(@as(?u32, null), (try queue.receive().syncWait(.{})).?[0]);
    var semaphore = try ex.sync.Semaphore.init(0, 1);
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expectEqual(null, try semaphore.acquire().syncWait(.{ .stop_token = stop.token() }));
    try semaphore.release();
    _ = try semaphore.acquire().syncWait(.{});
}

test "acquirePermit moves a permit and Permit.hold releases on every completion channel" {
    var permits = try ex.sync.Semaphore.init(1, 1);
    const Consume = struct {
        fn ok(input: ex.sync.Semaphore.Permit) void {
            var permit = input;
            permit.release();
        }
        fn fail(input: ex.sync.Semaphore.Permit) !void {
            var permit = input;
            defer permit.release();
            return error.Boom;
        }
        fn stop(permit: ex.sync.Semaphore.Permit) ex.sync.Semaphore.Permit.Hold.LetValue(ex.JustStopped(.{}), .{}) {
            return permit.hold().letValue(ex.justStopped(ex.Values(.{})), .{});
        }
    };
    _ = try permits.acquirePermit().then(Consume.ok, .{}).syncWait(.{});
    try t.expectEqual(@as(usize, 1), permits.available);
    try t.expectError(error.Boom, permits.acquirePermit().then(Consume.fail, .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 1), permits.available);
    try t.expectEqual(null, try permits.acquirePermit().letValue(Consume.stop, .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 1), permits.available);

    var p = (try permits.acquirePermit().syncWait(.{})).?[0];
    var p1 = p.move();
    try t.expect(p.semaphore == null);
    try t.expectEqual(@as(usize, 0), permits.available);
    p1.release();
    p1.release(); // idempotent
    try t.expectEqual(@as(usize, 1), permits.available);

    // Permit.hold() releases on value, error, and stopped completion.
    const p2 = (try permits.acquirePermit().syncWait(.{})).?[0];
    try t.expectEqual(@as(usize, 0), permits.available);
    _ = try p2.hold().syncWait(.{});
    try t.expectEqual(@as(usize, 1), permits.available);

    const p3 = (try permits.acquirePermit().syncWait(.{})).?[0];
    try t.expectError(error.Boom, p3.hold().letValue(ex.justError(ex.Values(.{}), error.Boom), .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 1), permits.available);

    const p4 = (try permits.acquirePermit().syncWait(.{})).?[0];
    var stop_src: tokens.StopSource = .{};
    defer stop_src.deinit();
    _ = stop_src.requestStop();
    try t.expectEqual(null, try p4.hold().syncWait(.{ .stop_token = stop_src.token() }));
    try t.expectEqual(@as(usize, 1), permits.available);
}

test "resolver retains service identity and observes an expired deadline" {
    var worker = try ex.io.Worker.init(t.allocator, 1, 2);
    defer worker.deinit();
    var backend: Backend = .{};
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |host| {
        const remote = try ex.net.Endpoint.host(host, 123);
        const pc = ex.net.preconnection(.{ .remote = remote, .security = .plaintext }, ex.net.framing.byteStream(.{}));
        var result = (try pc.resolve(&backend, .{ .worker = &worker }).syncWait(Env)).?[0];
        defer result.deinit();
        try t.expect(result.items.len > 0);
        try t.expectEqualDeep(remote, result.identity);
        var owner: @TypeOf(pc).Connection(C) = .{};
        try t.expectError(error.TimedOut, pc.initiateInto(&backend, &owner, .{ .worker = &worker, .deadline = .{ .nanoseconds = 0 } }).syncWait(.{}));
        try t.expectError(error.ResourceClosed, owner.close().syncWait(.{}));
    }
}

test "bounded channel hands off FIFO waiters and cancellation removes the middle node" {
    const Receiver = struct {
        token: tokens.StopToken = .{},
        terminal: ?completions.Completion(ex.Values(.{})) = null,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(self: *@This(), result: anyerror!ex.Values(.{})) void {
            _ = result catch |err| {
                self.terminal = .{ .err = err };
                return;
            };
            self.terminal = .{ .value = .{} };
        }
        pub fn setStopped(self: *@This()) void {
            self.terminal = .stopped;
        }
    };
    var queue = try ex.sync.Channel(u32).init(t.allocator, 1);
    defer queue.deinit();
    _ = try queue.send(0).syncWait(.{});
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var receivers = [_]Receiver{ .{}, .{ .token = stop.token() }, .{} };
    var operations: [3]connections.Connection(@TypeOf(queue.send(0)), *Receiver) = undefined;
    for (&operations, &receivers, 1..) |*op, *receiver, value| {
        var sender = queue.send(@intCast(value));
        connections.connectInto(op, &sender, receiver);
        op.start();
        try t.expect(receiver.terminal == null);
    }
    _ = stop.requestStop();
    try t.expect(receivers[1].terminal.? == .stopped);
    try t.expectEqual(@as(?u32, 0), (try queue.receive().syncWait(.{})).?[0]);
    try t.expect(receivers[0].terminal.? == .value);
    try t.expect(receivers[2].terminal == null);
    try t.expectEqual(@as(?u32, 1), (try queue.receive().syncWait(.{})).?[0]);
    try t.expect(receivers[2].terminal.? == .value);
    queue.close();
    try t.expectEqual(@as(?u32, 3), (try queue.receive().syncWait(.{})).?[0]);
}

test "worker queue remains full until a running blocking call returns after cancellation" {
    const Spec = struct {
        entered: *ex.RunLoop,
        gate: *ex.sync.Semaphore,
        pub const Values = ex.Values(.{});
        pub fn run(self: @This()) !Values {
            self.entered.finish();
            _ = try self.gate.acquire().syncWait(.{});
            return .{};
        }
    };
    const Receiver = struct {
        token: tokens.StopToken,
        done: ex.RunLoop = .{},
        terminal: ?completions.Completion(Spec.Values) = null,
        pub fn getEnv(self: *@This()) environment.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(self: *@This(), result: anyerror!Spec.Values) void {
            _ = result catch |err| return self.finish(.{ .err = err });
            self.finish(.{ .value = .{} });
        }
        pub fn setStopped(self: *@This()) void {
            self.finish(.stopped);
        }
        fn finish(self: *@This(), value: completions.Completion(Spec.Values)) void {
            self.terminal = value;
            self.done.finish();
        }
    };
    var worker = try ex.io.Worker.init(t.allocator, 1, 1);
    defer worker.deinit();
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var entered: ex.RunLoop = .{};
    var gate = try ex.sync.Semaphore.init(0, 1);
    const spec = Spec{ .entered = &entered, .gate = &gate };
    var job = ex.io.Worker.job(&worker, spec);
    var receiver: Receiver = .{ .token = source.token() };
    var operation: connections.Connection(@TypeOf(job), *Receiver) = undefined;
    connections.connectInto(&operation, &job, &receiver);
    operation.start();
    entered.run();
    const observed_error = ex.io.Worker.job(&worker, spec).syncWait(.{});
    _ = source.requestStop();
    const canceled_error = ex.io.Worker.job(&worker, spec).syncWait(.{});
    try gate.release();
    receiver.done.run();
    try t.expectError(error.WorkerQueueFull, observed_error);
    try t.expectError(error.WorkerQueueFull, canceled_error);
    try t.expect(receiver.terminal.? == .stopped);
}

const FileOpen = ex.fs.OpenFile(C);
const FileTicket = @FieldType(FileOpen.Values, "0");

test "repeat waits for both pipe closes before opening the next pair" {
    const Round = struct {
        backend: *Backend,
        count: *usize,
        ends: Pipe = undefined,
        const Close = cleanup.OnDeinit(Read.closeAsync).LetValue(cleanup.OnDeinit(WriteEnd.closeAsync), .{});
        pub fn call(self: *@This(), r: Read, w: WriteEnd) !Close.LetValue(ex.Just(.{bool}), .{}) {
            self.ends = .{ r, w };
            errdefer self.ends[0].deinit();
            errdefer self.ends[1].deinit();
            try t.expectEqual(2 * self.count.*, self.backend.closes);
            self.count.* += 1;
            return cleanup.onDeinit(&self.ends[0], Read.closeAsync)
                .letValue(cleanup.onDeinit(&self.ends[1], WriteEnd.closeAsync), .{})
                .letValue(ex.just(self.count.* == 3), .{});
        }
    };
    var backend: Backend = .{};
    var count: usize = 0;
    const body = ex.io.pipe.open(&backend, .{}).letValue(Round, .{ .backend = &backend, .count = &count });
    try t.expect((try body.repeatUntil().syncWait(Env)) != null);
    try t.expectEqual(6, backend.closes);
}

test "a file ticket survives acquisition cleanup and moves exactly once" {
    var backend: Backend = .{};
    var ticket = (try ex.fs.openFile(&backend, ex.fs.cwd, "/dev/null", .{}).retire().syncWait(.{})).?[0];
    defer ticket.deinit();
    const fd = ticket.fd;
    var moved = ticket.move();
    try t.expectEqual(-1, ticket.fd);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    moved.deinit();
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

test "release requires the last borrow and then closes admission" {
    var backend: Backend = .{};
    var owner: ex.fs.File(C) = .{};
    const open = ex.fs.openFile(&backend, ex.fs.cwd, "/dev/null", .{});
    _ = try open.then(Take(FileTicket, ex.fs.File(C)), .{&owner}).syncWait(.{});
    const view = owner.view();
    const control = view.control.?;
    try t.expect(control.acquire());
    try t.expectError(error.ResourceBusy, owner.release());
    control.drop();
    const fd = try owner.release();
    defer _ = linux.close(fd);
    try t.expectEqual(view.fd, fd);
    try t.expect(!control.acquire());
    try t.expectError(error.ResourceClosed, owner.release());
}

test "openDir keeps an independently opened file available for the downstream to take" {
    const OpenChild = struct {
        handle: DirHandle = undefined,
        pub fn call(self: *@This(), handle: DirHandle) cleanup.OnDeinit(DirHandle.closeAsync).LetValue(FileOpen, .{}) {
            self.handle = handle;
            const dir = handle.view();
            return cleanup.onDeinit(&self.handle, DirHandle.closeAsync).letValue(ex.fs.openFile(dir.context, dir, "null", .{}), .{});
        }
    };
    var backend: Backend = .{};
    var owner: ex.fs.File(C) = .{};
    const work = ex.fs.openDir(&backend, ex.fs.cwd, "/dev")
        .letValue(OpenChild, .{})
        .then(Take(FileTicket, ex.fs.File(C)), .{&owner});
    _ = try work.syncWait(Env);
    try t.expectEqual(1, backend.closes);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(owner.view().fd, linux.F.GETFD, 0)));
    _ = try owner.close().syncWait(.{});
}

test "file handles move through retirement and a scheduler hop before asynchronous close" {
    var backend: Backend = .{};
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    var handle = (try ex.fs.open(&backend, ex.fs.cwd, "/dev/null", .{})
        .retire().continuesOn(pool.getScheduler()).syncWait(Env)).?[0];
    defer handle.deinit();
    var moved = handle.move();
    defer moved.deinit();
    try t.expect(handle.ptr == null);
    const fd = moved.view().fd;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    _ = try moved.closeAsync().syncWait(.{});
    try t.expectEqual(1, backend.closes);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

test "pipe allocation failure releases a partially initialized pair" {
    var backend: Backend = .{};
    try t.expectError(error.MissingAllocator, ex.io.pipe.open(&backend, .{}).syncWait(.{}));
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    try t.expectError(error.OutOfMemory, ex.io.pipe.open(&backend, .{}).syncWait(.{ .allocator = failing.allocator() }));
    try t.expectEqual(failing.allocations, failing.deallocations);
}

test "syncWait copies the result and drives its start scheduler through asynchronous cleanup" {
    const Sender = struct {
        ran: *bool,
        failure: *?anyerror,
        const Self = @This();
        pub const Values = ex.Values(.{usize});
        pub fn Operation(comptime R: type) type {
            return struct {
                spec: Self,
                receiver: R,
                result: Values = .{42},
                pub fn start(self: *@This()) void {
                    self.receiver.setValue(self.result);
                }
                const Cleanup = environment.StartSchedulerOf(ex.protocol.receiver.EnvOf(R)).Schedule.Then(finish, .{*bool}).UponError(fail, .{*?anyerror});
                pub fn deinit(self: *@This()) Cleanup {
                    self.result[0] = 0;
                    const scheduler = self.receiver.getEnv().getStartScheduler() catch unreachable;
                    return scheduler.schedule().then(finish, .{self.spec.ran}).uponError(fail, .{self.spec.failure});
                }
                fn finish(ran: *bool) void {
                    ran.* = true;
                }
                fn fail(failure: *?anyerror, err: anyerror) void {
                    failure.* = err;
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .spec = self, .receiver = receiver };
        }
    };

    var ran = false;
    var failure: ?anyerror = null;
    const result = try ex.execution.sender.asSender(Sender{ .ran = &ran, .failure = &failure }).syncWait(.{});
    try t.expectEqual(42, result.?[0]);
    try t.expectEqual(null, failure);
    try t.expect(ran);
}

const CopyProbe = struct {
    reads: usize = 0,
    writes: usize = 0,
    active: bool = false,
    overlap: bool = false,
    mode: enum { normal, eof, invalid, short } = .normal,
    cancel: ?*tokens.StopSource = null,

    pub fn readSome(self: *CopyProbe, buffer: []u8) Count {
        self.reads += 1;
        buffer[0] = 'x';
        return self.count(switch (self.mode) {
            .eof => 0,
            .invalid => buffer.len + 1,
            else => 1,
        });
    }

    pub fn writeAll(self: *CopyProbe, buffer: []const u8) Count {
        self.writes += 1;
        return self.count(if (self.mode == .short) 0 else buffer.len);
    }

    fn count(self: *CopyProbe, n: usize) Count {
        if (self.active) self.overlap = true;
        self.active = true;
        return .{ .probe = self, .n = n };
    }

    // Hold the scratch borrow until the trampoline runs the cleanup.
    const Count = struct {
        probe: *CopyProbe,
        n: usize,
        pub const Values = ex.Values(.{usize});
        pub fn connectInto(self: Count, out: anytype, receiver: anytype) void {
            out.* = .{ .probe = self.probe, .output = .{self.n}, .receiver = .init(receiver) };
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                probe: *CopyProbe,
                output: Values,
                receiver: ex.execution.receiver.Receiver(Values, R),

                pub fn start(self: *@This()) void {
                    self.receiver.setValue(self.output);
                }
                pub fn deinit(self: *@This()) ex.TrampolineScheduler.Schedule.Then(release, .{*CopyProbe}) {
                    return (ex.TrampolineScheduler{ .max_depth = 1 }).schedule().then(release, .{self.probe});
                }
                fn release(probe: *CopyProbe) void {
                    probe.active = false;
                    if (probe.cancel) |stop| _ = stop.requestStop();
                }
            };
        }
    };
};

test "copy retires each borrow before reusing scratch and resets its total under repeat" {
    const Check = struct {
        fn done(rounds: *usize, n: u64) !bool {
            try t.expectEqual(1024, n);
            rounds.* += 1;
            return rounds.* == 2;
        }
    };
    var probe: CopyProbe = .{};
    var scratch: [3]u8 = undefined;
    var rounds: usize = 0;
    const transfer = ex.io.copy(&probe, &probe, &scratch, .{ .max_bytes = 1024 });
    try t.expectEqual(0, probe.reads);
    try t.expect((try transfer.then(Check.done, .{&rounds}).repeatUntil().syncWait(.{})) != null);
    try t.expectEqual(2048, probe.reads);
    try t.expectEqual(probe.reads, probe.writes);
    try t.expect(!probe.active and !probe.overlap);
}

test "copy validates counts and stops before constructing a writer after cancelled cleanup" {
    var probe: CopyProbe = .{};
    var scratch: [4]u8 = undefined;
    const empty = ex.io.copy(&probe, &probe, &.{}, .{ .max_bytes = 0 });
    try t.expectError(error.EmptyScratch, empty.syncWait(.{}));
    try t.expectEqual(0, (try ex.io.copy(&probe, &probe, &scratch, .{ .max_bytes = 0 }).syncWait(.{})).?[0]);
    try t.expectEqual(0, probe.reads);
    const transfer = ex.io.copy(&probe, &probe, &scratch, .{ .max_bytes = 2 });
    probe.mode = .eof;
    try t.expectEqual(0, (try transfer.syncWait(.{})).?[0]);
    probe.mode = .invalid;
    try t.expectError(error.InvalidReadCount, transfer.syncWait(.{}));
    try t.expectEqual(0, probe.writes);
    probe.mode = .short;
    try t.expectError(error.ShortWrite, transfer.syncWait(.{}));
    try t.expectEqual(1, probe.writes);
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    probe.mode = .normal;
    probe.cancel = &stop;
    try t.expectEqual(null, try transfer.syncWait(.{ .stop_token = stop.token() }));
    try t.expectEqual(null, try empty.syncWait(.{ .stop_token = stop.token() }));
    try t.expectEqual(1, probe.writes);
    try t.expect(!probe.active and !probe.overlap);
}
