const std = @import("std");
const ex = @import("zigexec");
const linux = std.os.linux;
const t = std.testing;

const Backend = struct {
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
        pub fn call(self: @This(), ticket: Ticket) !void {
            try ticket.take(self.owner);
            try t.expectError(error.ResourceAlreadyTaken, ticket.take(self.owner));
        }
    };
}

const C = *Backend;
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
        const first = (try server.view().receive(&received, .{}).syncWait(.{})).?[0];
        try t.expectEqualStrings("abc", first.fragment.payload);
        try t.expectEqual(P.ConnectionView(C).Received.eof, (try server.view().receive(&received, .{}).syncWait(.{})).?[0]);
        const stale = server.view();
        _ = try server.close().syncWait(.{});
        try t.expectError(error.ResourceClosed, stale.receive(&received, .{}).syncWait(.{}));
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
        pub fn call(_: @This(), file: ex.fs.FileView(C)) ex.fs.FileView(C).WriteAll {
            return file.writeAllAt("payload", 0);
        }
    };
    const written = (try ex.fs.open(&backend, dir, path, .{ .flags = .{ .ACCMODE = .WRONLY } })
        .letValue(Write, .{})
        .retire()
        .syncWait(.{})).?[0];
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
        const Visit = struct {
            found: *bool,
            pub fn call(self: @This(), item: ex.fs.Entry) ex.Just(.{}) {
                if (std.mem.eql(u8, item.name, path ++ ".renamed")) self.found.* = true;
                return ex.just(.{});
            }
        };
        const Entries = ex.fs.DirView(C).Entries;
        pub fn call(self: @This(), view: ex.fs.DirView(C)) ex.Pipeline(Entries, ex.pipe.Identity, ex.sink.Push(Visit, .{})) {
            return ex.sender(view.entries(self.options), ex.pipe.identity(), ex.sink.push(Visit, .{ .found = self.found }));
        }
    };
    _ = try ex.fs.openDir(&backend, dir, ".")
        .letValue(Scan, .{ .found = &found, .options = ex.fs.EntriesOptions{ .worker = &worker, .scratch = &scratch } })
        .retire()
        .syncWait(.{});
    try t.expect(found);
    try t.expectEqual(2, backend.closes);
    _ = try dir.unlinkAt(path ++ ".renamed", 0).syncWait(.{});

    // Compose two pipes opened in parallel via whenAll with automatic async cleanup.
    const PipeTransfer = struct {
        scratch: []u8,
        output: *[6]u8,
        pub fn call(
            self: @This(),
            read: ex.pipe.ReadView(C),
            write: ex.pipe.WriteView(C),
            out_read: ex.pipe.ReadView(C),
            out_write: ex.pipe.WriteView(C),
        ) ex.pipe.WriteView(C).WriteAll
            .LetValue(ex.pipe.WriteView(C).Close, .{})
            .LetValue(ex.pipe.ReadView(C).Readable, .{})
            .LetValue(ex.io.Copy(ex.pipe.ReadView(C), ex.pipe.WriteView(C)), .{})
            .LetValue(ex.io.Copy(ex.pipe.ReadView(C), ex.pipe.WriteView(C)), .{})
            .LetValue(ex.pipe.ReadView(C).ReadExact, .{})
        {
            return write.writeAll("abcdef")
                .letValue(write.close(), .{})
                .letValue(read.readable(), .{})
                .letValue(ex.io.copy(read, out_write, self.scratch[0..3], .{ .max_bytes = 4 }), .{})
                .letValue(ex.io.copy(read, out_write, self.scratch[0..3], .{}), .{})
                .letValue(out_read.readExact(self.output), .{});
        }
    };
    var bytes: [6]u8 = undefined;
    const copied = (try ex.whenAll(.{ ex.pipe.open(&backend, .{}), ex.pipe.open(&backend, .{}) })
        .letValue(PipeTransfer, .{ .scratch = &scratch, .output = &bytes })
        .retire()
        .syncWait(.{})).?[0];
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
        pub fn call(_: @This(), _: ex.fs.FileView(C)) u8 {
            return 9;
        }
    };
    _ = try ex.fs.open(&backend, dir, "/dev/null", .{})
        .then(ReturnByte, .{})
        .retire()
        .then(VerifyClosed, .{ &backend, 7 })
        .syncWait(.{});
    try t.expectEqual(7, backend.closes);

    // Missing allocator fails explicitly instead of falling back to page_allocator.
    try t.expectError(error.MissingAllocator, ex.sync.channel(u8, .{ .capacity = 1 }).letValue(struct {
        pub fn call(_: @This(), _: ex.sync.ChannelView(u8)) ex.Just(.{}) {
            return ex.just(.{});
        }
    }, .{}).syncWait(.{}));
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
    try t.expectError(error.InvalidPeriod, ex.sender(ex.time.ticks(&backend, 0), ex.pipe.identity(), ex.sink.push(Handle, .{})).syncWait(.{}));
    try t.expectError(error.TickHandled, ex.sender(ex.time.ticks(&backend, 1000), ex.pipe.identity(), ex.sink.push(Handle, .{})).syncWait(.{}));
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
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    try t.expectEqual(null, try semaphore.acquire().syncWait(.{ .stop_token = stop.token() }));
    try semaphore.release();
    _ = try semaphore.acquire().syncWait(.{});
}

test "semaphore acquirePermit auto-releases untaken tickets and Permit.hold releases on every completion channel" {
    var permits = try ex.sync.Semaphore.init(1, 1);

    // 1. Untaken ticket is released automatically on value, error, and stopped completion.
    const Ignore = struct {
        fn ok(_: ex.sync.Semaphore.PermitTicket) void {}
        fn fail(_: ex.sync.Semaphore.PermitTicket) !void {
            return error.Boom;
        }
        fn stop(_: ex.sync.Semaphore.PermitTicket) ex.JustStopped(.{}) {
            return ex.justStopped(ex.Values(.{}));
        }
    };
    _ = try permits.acquirePermit().then(Ignore.ok, .{}).syncWait(.{});
    try t.expectEqual(@as(usize, 1), permits.available);
    try t.expectError(error.Boom, permits.acquirePermit().then(Ignore.fail, .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 1), permits.available);
    try t.expectEqual(null, try permits.acquirePermit().letValue(Ignore.stop, .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 1), permits.available);

    // 2. ticket.take() transfers once; second take fails; untaken cleanup does not double-release.
    const TakeOnce = struct {
        fn call(ticket: ex.sync.Semaphore.PermitTicket) !ex.sync.Semaphore.Permit {
            const permit = try ticket.take();
            try t.expectError(error.ResourceAlreadyTaken, ticket.take());
            return permit;
        }
    };
    var p1 = (try permits.acquirePermit().then(TakeOnce.call, .{}).syncWait(.{})).?[0];
    try t.expectEqual(@as(usize, 0), permits.available);
    p1.release();
    p1.release(); // idempotent
    try t.expectEqual(@as(usize, 1), permits.available);

    // 3. Permit.hold() releases on value, error, and stopped completion.
    const p2 = (try permits.acquirePermit().then(TakeOnce.call, .{}).syncWait(.{})).?[0];
    try t.expectEqual(@as(usize, 0), permits.available);
    _ = try p2.hold().syncWait(.{});
    try t.expectEqual(@as(usize, 1), permits.available);

    const p3 = (try permits.acquirePermit().then(TakeOnce.call, .{}).syncWait(.{})).?[0];
    try t.expectError(error.Boom, p3.hold().letValue(ex.justError(ex.Values(.{}), error.Boom), .{}).syncWait(.{}));
    try t.expectEqual(@as(usize, 1), permits.available);

    const p4 = (try permits.acquirePermit().then(TakeOnce.call, .{}).syncWait(.{})).?[0];
    var stop_src: ex.StopSource = .{};
    defer stop_src.deinit();
    _ = stop_src.requestStop();
    try t.expectEqual(null, try p4.hold().syncWait(.{ .stop_token = stop_src.token() }));
    try t.expectEqual(@as(usize, 1), permits.available);
}

test "resolver retains service identity and observes an expired deadline" {
    var worker = try ex.io.Worker.init(t.allocator, 1, 2);
    defer worker.deinit();
    var backend: Backend = .{};
    const TakeAddresses = struct {
        pub fn call(_: @This(), list: ex.net.AddressList) !ex.net.Addresses {
            return list.take();
        }
    };
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |host| {
        const remote = try ex.net.Endpoint.host(host, 123);
        const pc = ex.net.preconnection(.{ .remote = remote, .security = .plaintext }, ex.net.framing.byteStream(.{}));
        var result = (try pc.resolve(&backend, .{ .worker = &worker }).then(TakeAddresses, .{}).syncWait(Env)).?[0];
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
        token: ex.StopToken = .{},
        terminal: ?ex.Completion(ex.Values(.{})) = null,
        pub fn getEnv(self: *@This()) ex.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(self: *@This(), _: *const ex.Values(.{})) void {
            self.terminal = .{ .value = .{} };
        }
        pub fn setError(self: *@This(), err: anyerror) void {
            self.terminal = .{ .err = err };
        }
        pub fn setStopped(self: *@This()) void {
            self.terminal = .stopped;
        }
    };
    var queue = try ex.sync.Channel(u32).init(t.allocator, 1);
    defer queue.deinit();
    _ = try queue.send(0).syncWait(.{});
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    var receivers = [_]Receiver{ .{}, .{ .token = stop.token() }, .{} };
    var operations: [3]ex.Connection(@TypeOf(queue.send(0)), *Receiver) = undefined;
    for (&operations, &receivers, 1..) |*op, *receiver, value| {
        ex.connectInto(op, queue.send(@intCast(value)), receiver);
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
        token: ex.StopToken,
        done: ex.RunLoop = .{},
        terminal: ?ex.Completion(Spec.Values) = null,
        pub fn getEnv(self: *@This()) ex.Env {
            return .{ .stop_token = self.token };
        }
        pub fn setValue(self: *@This(), _: *const Spec.Values) void {
            self.finish(.{ .value = .{} });
        }
        pub fn setError(self: *@This(), err: anyerror) void {
            self.finish(.{ .err = err });
        }
        pub fn setStopped(self: *@This()) void {
            self.finish(.stopped);
        }
        fn finish(self: *@This(), value: ex.Completion(Spec.Values)) void {
            self.terminal = value;
            self.done.finish();
        }
    };
    var worker = try ex.io.Worker.init(t.allocator, 1, 1);
    defer worker.deinit();
    var source: ex.StopSource = .{};
    defer source.deinit();
    var entered: ex.RunLoop = .{};
    var gate = try ex.sync.Semaphore.init(0, 1);
    const job = ex.io.Worker.job(&worker, Spec{ .entered = &entered, .gate = &gate });
    var receiver: Receiver = .{ .token = source.token() };
    var operation: ex.Connection(@TypeOf(job), *Receiver) = undefined;
    ex.connectInto(&operation, job, &receiver);
    operation.start();
    entered.run();
    const observed_error = job.syncWait(.{});
    _ = source.requestStop();
    const canceled_error = job.syncWait(.{});
    try gate.release();
    receiver.done.run();
    try t.expectError(error.WorkerQueueFull, observed_error);
    try t.expectError(error.WorkerQueueFull, canceled_error);
    try t.expect(receiver.terminal.? == .stopped);
}

const FileOpen = ex.fs.OpenFile(C);
const FileTicket = @FieldType(FileOpen.Values, "0");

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
        pub fn call(_: @This(), dir: ex.fs.DirView(C)) FileOpen {
            return ex.fs.openFile(dir.context, dir, "null", .{});
        }
    };
    var backend: Backend = .{};
    var owner: ex.fs.File(C) = .{};
    const work = ex.fs.openDir(&backend, ex.fs.cwd, "/dev")
        .letValue(OpenChild, .{})
        .then(Take(FileTicket, ex.fs.File(C)), .{&owner});
    _ = try work.syncWait(.{});
    try t.expectEqual(1, backend.closes);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(owner.view().fd, linux.F.GETFD, 0)));
    _ = try owner.close().syncWait(.{});
}

test "the last split owner closes an untaken descriptor after replay" {
    const Inspect = struct {
        pub fn call(_: @This(), ticket: FileTicket) i32 {
            return ticket.slot.load(.acquire);
        }
    };
    var backend: Backend = .{};
    var shared = try ex.fs.openFile(&backend, ex.fs.cwd, "/dev/null", .{}).split(t.allocator);
    var owner = shared.clone();
    const fd = (try shared.sender().then(Inspect, .{}).syncWait(.{})).?[0];
    shared.deinit();
    try t.expectEqual(fd, (try owner.sender().then(Inspect, .{}).syncWait(.{})).?[0]);
    owner.deinit();
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
}

test "split retains an owning result across a downstream scheduler hop after its owner is dropped" {
    const Shared = ex.Shared(FileOpen);
    const Drop = struct {
        shared: *Shared,
        pub fn call(self: @This(), ticket: FileTicket) FileTicket {
            self.shared.deinit();
            return ticket;
        }
    };
    var backend: Backend = .{};
    var shared = try ex.fs.openFile(&backend, ex.fs.cwd, "/dev/null", .{}).split(t.allocator);
    const pool = try ex.ThreadPool.init(t.allocator, 1);
    defer pool.deinit();
    var file: ex.fs.File(C) = .{};
    const result = shared.sender().then(Drop, .{&shared}).continuesOn(pool.getScheduler());
    _ = try result.then(Take(FileTicket, ex.fs.File(C)), .{&file}).syncWait(.{});
    _ = try file.close().syncWait(.{});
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
                    self.receiver.setValue(&self.result);
                }
                pub fn cleanup(self: *@This(), continuation: anytype) void {
                    const Job = struct {
                        task: ex.ScheduleTask = .{ .run = finish },
                        ran: *bool,
                        after: @TypeOf(continuation),
                        fn finish(task: *ex.ScheduleTask) void {
                            const job: *@This() = @fieldParentPtr("task", task);
                            job.ran.* = true;
                            const after = job.after;
                            t.allocator.destroy(job);
                            after.run();
                        }
                    };
                    const job = t.allocator.create(Job) catch unreachable;
                    job.* = .{ .ran = self.spec.ran, .after = continuation };
                    self.result[0] = 0;
                    const scheduler = self.receiver.getEnv().getStartScheduler() catch unreachable;
                    scheduler.submit(&job.task) catch |err| {
                        t.allocator.destroy(job);
                        self.spec.failure.* = err;
                        continuation.run();
                    };
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .spec = self, .receiver = receiver };
        }
    };

    var ran = false;
    var failure: ?anyerror = null;
    const result = try ex.asSender(Sender{ .ran = &ran, .failure = &failure }).syncWait(.{});
    try t.expectEqual(42, result.?[0]);
    try t.expectEqual(null, failure);
    try t.expect(ran);
}
