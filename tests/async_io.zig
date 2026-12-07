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
    var address = try (try ex.net.Endpoint.parse("127.0.0.1", 0)).encode();
    switch (linux.errno(linux.bind(@intCast(fd), address.ptr(), address.len))) {
        .ACCES, .PERM => return error.SkipZigTest,
        .SUCCESS => {},
        else => return error.BindUnavailable,
    }
}

test "stream owners transfer exactly once and exchange bytes over IPv4, IPv6 and Unix" {
    try requireLoopback();
    var backend: Backend = .{};
    var name: [64]u8 = undefined;
    const unique_path = try std.fmt.bufPrint(&name, "zigexec-async-test-{d}", .{linux.getpid()});
    const addresses = [_]ex.net.Endpoint{
        try ex.net.Endpoint.parse("127.0.0.1", 0),
        try ex.net.Endpoint.parse("::1", 0),
        try ex.net.Endpoint.unixAbstract(unique_path),
    };
    for (addresses) |initial| {
        const Listener = ex.net.Listener(C);
        const Stream = ex.net.TcpStream(C);
        var listener: Listener = .{};
        var client: Stream = .{};
        var server: Stream = .{};
        const listen = ex.net.listen(&backend, initial, .{});
        _ = try listen.then(Take(@FieldType(@TypeOf(listen).Values, "0"), Listener), .{&listener}).syncWait(.{});
        errdefer _ = listener.close().syncWait(.{}) catch {};
        const endpoint = try listener.view().localEndpoint();
        const dial = ex.net.dial(&backend, endpoint, .{ .deadline = ex.time.Instant.now().add(std.time.ns_per_s) });
        // The mock timer completes inline. A synchronous successful connect wins.
        _ = try dial.then(Take(@FieldType(@TypeOf(dial).Values, "0"), Stream), .{&client}).syncWait(.{});
        errdefer _ = client.close().syncWait(.{}) catch {};
        _ = try listener.view().accept().then(Take(ex.net.Accepted(C), Stream), .{&server}).syncWait(.{});
        errdefer _ = server.close().syncWait(.{}) catch {};
        _ = try client.view().sendAll("abc").syncWait(.{});
        _ = try client.view().shutdownWrite().syncWait(.{});
        var received: [3]u8 = undefined;
        try t.expectEqual(3, (try server.view().recvExact(&received).syncWait(.{})).?[0]);
        try t.expectEqualStrings("abc", &received);
        const Check = struct {
            pub fn call(_: @This(), _: []const u8) ex.JustError(.{}) {
                return ex.justError(ex.Values(.{}), error.ExpectedEof);
            }
        };
        _ = try ex.seq.forEach(server.view().chunks(.{}), Check{}).syncWait(Env);
        const stale = server.view();
        _ = try server.close().syncWait(.{});
        try t.expectError(error.ResourceClosed, stale.recv(&received).syncWait(.{}));
        _ = try client.close().syncWait(.{});
        _ = try listener.close().syncWait(.{});
    }
}

test "UDP datagrams distinguish empty, exact-size and truncated receives" {
    try requireLoopback();
    var backend: Backend = .{};
    const Socket = ex.net.DatagramSocket(C);
    var source: Socket = .{};
    var target: Socket = .{};
    const bind = ex.net.bindDatagram(&backend, try ex.net.Endpoint.parse("127.0.0.1", 0), .{});
    const Claim = Take(@FieldType(@TypeOf(bind).Values, "0"), Socket);
    _ = try bind.then(Claim, .{&source}).syncWait(.{});
    defer _ = source.close().syncWait(.{}) catch {};
    _ = try bind.then(Claim, .{&target}).syncWait(.{});
    defer _ = target.close().syncWait(.{}) catch {};
    const peer = try target.view().localEndpoint();
    var buffer: [3]u8 = undefined;
    for ([_][]const u8{ "", "abc", "abcdef" }) |message| {
        try t.expectEqual(message.len, (try source.view().sendTo(message, peer).syncWait(.{})).?[0]);
        const result = (try target.view().recvFrom(&buffer).syncWait(.{})).?[0];
        try t.expectEqual(@min(message.len, buffer.len), result.copied_len);
        try t.expectEqual(message.len > buffer.len, result.truncated);
        try t.expectEqual(try source.view().localEndpoint(), result.peer.?);
    }
}

test "scoped files, metadata, directory batches, pipe readiness and bounded copy" {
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
    try t.expectEqual(7, (try ex.fs.withFile(&backend, dir, path, .{ .flags = .{ .ACCMODE = .WRONLY } }, Write{}).syncWait(.{})).?[0]);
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
        const Sequence = @TypeOf(@as(ex.fs.DirView(C), undefined).entries(undefined));
        pub fn call(self: @This(), view: ex.fs.DirView(C)) ex.Sender(ex.seq.ForEach(Sequence, Visit)) {
            return ex.seq.forEach(view.entries(self.options), Visit{ .found = self.found });
        }
    };
    _ = try ex.fs.withDir(&backend, dir, ".", Scan{ .found = &found, .options = .{ .worker = &worker, .scratch = &scratch } }).syncWait(.{});
    try t.expect(found);
    _ = try dir.unlinkAt(path ++ ".renamed", 0).syncWait(.{});

    var read: ex.pipe.ReadEnd(C) = .{};
    var write: ex.pipe.WriteEnd(C) = .{};
    var output: ex.pipe.ReadEnd(C) = .{};
    var sink: ex.pipe.WriteEnd(C) = .{};
    try ex.pipe.open(&backend, &read, &write, .{});
    try ex.pipe.open(&backend, &output, &sink, .{});
    defer _ = read.close().syncWait(.{}) catch {};
    defer _ = output.close().syncWait(.{}) catch {};
    defer _ = sink.close().syncWait(.{}) catch {};
    _ = try write.view().writeAll("abcdef").syncWait(.{});
    _ = try write.close().syncWait(.{});
    _ = try read.view().readable().syncWait(.{});
    try t.expectEqual(4, (try ex.io.copy(read.view(), sink.view(), scratch[0..3], .{ .max_bytes = 4 }).syncWait(.{})).?[0]);
    try t.expectEqual(2, (try ex.io.copy(read.view(), sink.view(), scratch[0..3], .{}).syncWait(.{})).?[0]);
    var bytes: [6]u8 = undefined;
    _ = try output.view().readExact(&bytes).syncWait(.{});
    try t.expectEqualStrings("abcdef", &bytes);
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
    try t.expectError(error.TimedOut, ex.time.withTimeout(&backend, target, 0).syncWait(.{}));
    try t.expect(!touched);
    _ = try ex.time.withTimeout(&backend, target, std.time.ns_per_s).syncWait(.{});
    try t.expect(touched);
    const Handle = struct {
        pub fn call(_: @This(), _: ex.time.Tick) ex.JustError(.{}) {
            return ex.justError(ex.Values(.{}), error.TickHandled);
        }
    };
    try t.expectError(error.TickHandled, ex.seq.forEach(try ex.time.ticks(&backend, 1000), Handle{}).syncWait(.{}));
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

test "bounded resolver parses numeric addresses and looks up localhost, sharing candidate deadline" {
    var worker = try ex.io.Worker.init(t.allocator, 1, 2);
    defer worker.deinit();
    const options: ex.net.ResolveOptions = .{ .allocator = t.allocator, .worker = &worker };
    const TakeAddresses = struct {
        pub fn call(_: @This(), list: ex.net.AddressList) !ex.net.Addresses {
            return list.take();
        }
    };
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |host| {
        var result = (try ex.net.resolve(host, 123, options).then(TakeAddresses, .{}).syncWait(.{})).?[0];
        defer result.deinit();
        try t.expect(result.items.len > 0);
    }
    var backend: Backend = .{};
    const dial = ex.net.dialHost(&backend, "localhost", 1, .{ .resolve = options, .deadline = .{ .nanoseconds = 0 } });
    const Ignore = struct {
        pub fn call(_: @This(), _: @FieldType(@TypeOf(dial).Values, "0")) void {}
    };
    try t.expectError(error.TimedOut, dial.then(Ignore, .{}).syncWait(.{}));
}

test "pre-canceled service acquires no listener and service uses the shared context" {
    var backend: Backend = .{};
    const Handler = struct {
        pub fn call(_: @This(), _: ex.net.TcpStreamView(C)) ex.Just(.{}) {
            return ex.just(.{});
        }
    };
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const endpoint = try ex.net.Endpoint.parse("127.0.0.1", 0);
    try t.expectEqual(null, try ex.net.serve(&backend, endpoint, .{}, Handler{}).syncWait(.{ .stop_token = stop.token(), .allocator = t.allocator }));
    try requireLoopback();
    try t.expectError(error.InvalidPermitCount, ex.net.serve(&backend, endpoint, .{ .max_connections = 0 }, Handler{}).syncWait(Env));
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

const FileOpen = @TypeOf(ex.fs.openFile(@as(C, undefined), ex.fs.cwd, "/dev/null", .{}));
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

test "withDir keeps an independently opened file available for the downstream to take" {
    const OpenChild = struct {
        pub fn call(_: @This(), dir: ex.fs.DirView(C)) FileOpen {
            return ex.fs.openFile(dir.context, dir, "null", .{});
        }
    };
    var backend: Backend = .{};
    var owner: ex.fs.File(C) = .{};
    const scoped = ex.fs.withDir(&backend, ex.fs.cwd, "/dev", OpenChild{});
    _ = try scoped.then(Take(FileTicket, ex.fs.File(C)), .{&owner}).syncWait(.{});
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

const CleanupProbe = struct {
    counter: *usize,
    terminal: enum { value, err, stopped } = .value,
    pub const Values = ex.Values(.{});

    pub fn Operation(comptime R: type) type {
        return struct {
            spec: CleanupProbe,
            receiver: R,

            pub fn start(self: *@This()) void {
                switch (self.spec.terminal) {
                    .value => self.receiver.setValue(&.{}),
                    .err => self.receiver.setError(error.ReleaseFailed),
                    .stopped => self.receiver.setStopped(),
                }
            }
            pub fn cleanup(self: *@This(), continuation: anytype) void {
                self.spec.counter.* += 1;
                continuation.run();
            }
        };
    }
    pub fn connectInto(self: CleanupProbe, out: anytype, receiver: anytype) void {
        out.* = .{ .spec = self, .receiver = receiver };
    }
};

test "Pull cleans up every retire sender before reuse or terminal completion" {
    const Producer = struct {
        release: CleanupProbe,
        next: u8 = 0,

        pub fn pull(self: *@This()) ex.Just(.{?u8}) {
            self.next += 1;
            return ex.just(.{@as(?u8, if (self.next <= 3) self.next else null)});
        }
        pub fn retire(self: *@This()) ex.Sender(CleanupProbe) {
            return ex.asSender(self.release);
        }
    };
    const Check = struct {
        counter: *usize,
        pub fn call(self: @This(), item: u8) !ex.Just(.{}) {
            try t.expectEqual(@as(usize, item - 1), self.counter.*);
            return ex.just(.{});
        }
    };
    var cleaned: usize = 0;
    const sequence: ex.seq.Pull(Producer) = .{ .producer = .{ .release = .{ .counter = &cleaned } } };
    _ = try ex.seq.forEach(sequence, Check{ .counter = &cleaned }).syncWait(.{});
    try t.expectEqual(3, cleaned);

    var failing = sequence;
    cleaned = 0;
    failing.producer.release.terminal = .err;
    try t.expectError(error.ReleaseFailed, ex.seq.forEach(failing, Check{ .counter = &cleaned }).syncWait(.{}));
    try t.expectEqual(1, cleaned);

    cleaned = 0;
    failing.producer.release.terminal = .stopped;
    try t.expectEqual(null, try ex.seq.forEach(failing, Check{ .counter = &cleaned }).syncWait(.{}));
    try t.expectEqual(1, cleaned);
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
