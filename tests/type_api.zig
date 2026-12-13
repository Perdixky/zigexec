const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;
const MockIo = @import("io.zig").Backend;

fn double(n: i64) i64 {
    return n * 2;
}
fn makeNumber(n: i64) ex.Just(.{i64}) {
    return ex.just(.{n});
}
fn makeWork(n: i64) ex.Just(.{i64}).Then(double, .{}).StartsOn(ex.InlineScheduler) {
    return ex.just(.{n}).then(double, .{}).startsOn(ex.InlineScheduler{});
}

test "named constructors are exact return types and support type-level composition" {
    const number: ex.Just(.{i64}) = makeNumber(21);
    const transformed: ex.Then(ex.Just(.{i64}), double, .{}) = number.then(double, .{});
    try t.expectEqual(42, (try transformed.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(42, (try makeWork(21).syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    const empty: ex.Just(.{}) = ex.just(.{});
    const joined: ex.WhenAll(.{ @TypeOf(transformed), @TypeOf(empty) }) = ex.whenAll(.{ transformed, empty });
    try t.expectEqual(42, (try joined.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    const moved: ex.ContinuesOn(@TypeOf(joined), ex.InlineScheduler) = joined.continuesOn(ex.InlineScheduler{});
    const cancellable: @TypeOf(moved).WithStopToken = moved.withStopToken(.{});
    try t.expectEqual(42, (try cancellable.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    const nothing: ex.WhenAll(.{}) = ex.whenAll(.{});
    try t.expect((try nothing.syncWait(.{ .allocator = std.testing.allocator })) != null);
}

test "scheduler entry points name the same types" {
    const scheduler: ex.InlineScheduler = .{};
    const scheduled: ex.Schedule(ex.InlineScheduler) = scheduler.schedule();
    try t.expectEqual(@TypeOf(scheduled), @TypeOf(ex.schedule(scheduler)));
    try t.expectEqual(@TypeOf(scheduled), @TypeOf(ex.asSender(scheduled)));
    try t.expectEqual(@TypeOf(scheduled), ex.Sender(@TypeOf(scheduled)));
    var loop: ex.RunLoop = .{};
    const queue: ex.RunLoop.Scheduler = loop.getScheduler();
    const queued: ex.Schedule(ex.RunLoop.Scheduler) = queue.schedule();
    try t.expectEqual(@TypeOf(queued), @TypeOf(ex.schedule(queue)));
}

test "typed errors stopped and recovery constructors" {
    const Recover = struct {
        fn value(_: anyerror) i64 {
            return 21;
        }
        fn sender(_: anyerror) ex.Just(.{i64}) {
            return ex.just(.{21});
        }
        fn stopped() i64 {
            return 7;
        }
        fn stoppedSender() ex.Just(.{i64}) {
            return ex.just(.{7});
        }
    };
    const failed: ex.JustError(.{i64}) = ex.justError(ex.Values(.{i64}), error.Broken);
    const recovered: ex.UponError(@TypeOf(failed), Recover.value, .{}) = failed.uponError(Recover.value, .{});
    try t.expectEqual(21, (try recovered.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    const continued: ex.LetError(@TypeOf(failed), Recover.sender, .{}) = failed.letError(Recover.sender, .{});
    try t.expectEqual(21, (try continued.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    const stopped: ex.JustStopped(.{i64}) = ex.justStopped(ex.Values(.{i64}));
    const resumed: ex.UponStopped(@TypeOf(stopped), Recover.stopped, .{}) = stopped.uponStopped(Recover.stopped, .{});
    try t.expectEqual(7, (try resumed.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    const resumed_sender: ex.LetStopped(@TypeOf(stopped), Recover.stoppedSender, .{}) = stopped.letStopped(Recover.stoppedSender, .{});
    try t.expectEqual(7, (try resumed_sender.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expect(!@hasDecl(ex, "Fn"));
    try t.expect(!@hasDecl(ex, "Bind"));
    try t.expect(!@hasDecl(ex, "bind"));
    const env: ex.ReadEnv = ex.readEnv();
    try t.expect(!(try env.syncWait(.{ .allocator = std.testing.allocator })).?[0].stop_token.stopPossible());
}

test "generic callable structs infer their return type from upstream values" {
    const Twice = struct {
        pub fn call(_: @This(), value: anytype) @TypeOf(value) {
            return value * 2;
        }
    };
    const small = ex.just(.{@as(u16, 21)}).then(Twice, .{});
    const big = ex.just(.{@as(i64, 21)}).then(Twice, .{});
    try t.expectEqual(u16, ex.meta.ValueOf(@TypeOf(small)));
    try t.expectEqual(i64, ex.meta.ValueOf(@TypeOf(big)));
    try t.expectEqual(42, (try small.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(42, (try big.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(u16, ex.meta.CallResult(Twice, ex.Values(.{u16})));
}

test "generic letValue infers a sender and its new value tuple" {
    const Duplicate = struct {
        pub fn call(_: @This(), value: anytype) ex.Just(.{ @TypeOf(value), bool }) {
            return ex.just(.{ value, true });
        }
    };
    const work: ex.LetValue(ex.Just(.{u16}), Duplicate, .{}) = ex.just(.{@as(u16, 42)}).letValue(Duplicate, .{});
    const result = (try work.syncWait(.{ .allocator = std.testing.allocator })).?;
    try t.expectEqual(ex.Values(.{ u16, bool }), @TypeOf(result));
    try t.expectEqual(42, result[0]);
    try t.expect(result[1]);
}

test "combinator captures preserve generic function identity and runtime state" {
    const Functions = struct {
        fn add(base: i64, value: i64) i64 {
            return base + value;
        }
        fn multiply(factor: *i64, value: anytype) @TypeOf(value) {
            return value * @as(@TypeOf(value), @intCast(factor.*));
        }
        fn duplicate(value: anytype) ex.Just(.{ @TypeOf(value), @TypeOf(value) }) {
            return ex.just(.{ value, value });
        }
    };
    const added: ex.Just(.{i64}).Then(Functions.add, .{i64}) = ex.just(.{40}).then(Functions.add, .{2});
    try t.expectEqual(42, (try added.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    var factor: i64 = 2;
    const work: ex.Just(.{i32})
        .Then(Functions.multiply, .{*i64})
        .LetValue(Functions.duplicate, .{}) = ex.just(.{@as(i32, 14)})
        .then(Functions.multiply, .{&factor})
        .letValue(Functions.duplicate, .{});
    factor = 3;
    const result = (try work.syncWait(.{ .allocator = std.testing.allocator })).?;
    try t.expectEqual(ex.Values(.{ i32, i32 }), @TypeOf(result));
    try t.expectEqual(42, result[0]);
    try t.expectEqual(42, result[1]);
}

test "deferred factories bind typed and generic literals in capture order" {
    const Adjust = struct {
        base: f32,
        scale: i64,

        fn adjust(base: f32, scale: anytype, x: f32) ex.Just(.{f32}) {
            return ex.just((x - base) * @as(f32, @floatFromInt(scale)));
        }
        pub fn call(self: @This(), x: f32) ex.Just(.{f32}) {
            return adjust(self.base, self.scale, x);
        }
    };
    const by_fn: ex.Upstream.LetValue(Adjust.adjust, .{ f32, i64 }) =
        ex.upstream().letValue(Adjust.adjust, .{ 1.5, 2 });
    const by_type: ex.Upstream.LetValue(Adjust, .{}) =
        ex.upstream().letValue(Adjust, .{ 1.5, 2 });
    inline for (.{ by_fn, by_type }) |body| {
        const work = ex.just(@as(f32, 4)).letValue(body, .{});
        try t.expectEqual(@as(f32, 5), (try work.syncWait(.{})).?[0]);
    }
}

test "generic callbacks retain error unions and support bulk argument inference" {
    const Functions = struct {
        fn checked(value: anytype) error{Zero}!@TypeOf(value) {
            if (value == 0) return error.Zero;
            return value;
        }
        fn factory(value: anytype) error{Zero}!ex.Just(.{@TypeOf(value)}) {
            if (value == 0) return error.Zero;
            return ex.just(.{value});
        }
        fn fill(buffer: anytype, index: usize, value: anytype) void {
            buffer[index] = value;
        }
    };
    try t.expectError(error.Zero, ex.just(.{0}).then(Functions.checked, .{}).syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectError(error.Zero, ex.just(.{0}).letValue(Functions.factory, .{}).syncWait(.{ .allocator = std.testing.allocator }));
    var buffer: [3]u8 = undefined;
    const work: ex.Bulk(ex.Just(.{u8}), Functions.fill, .{*[3]u8}) = ex.just(.{@as(u8, 42)}).bulk(3, Functions.fill, .{&buffer});
    _ = try work.syncWait(.{ .allocator = std.testing.allocator });
    try t.expectEqualSlices(u8, &.{ 42, 42, 42 }, &buffer);
}

test "I/O namespace specializes both type and value APIs for a backend" {
    const Io = ex.io.For(*MockIo);
    var context: MockIo = .{};
    var buffer: [4]u8 = undefined;
    const ReadBack = struct {
        context: *MockIo,
        buffer: []u8,
        pub fn call(self: @This(), _: usize) Io.ReadSome {
            return Io.readSome(self.context, 1, self.buffer, 0);
        }
    };
    const written: Io.WriteSome = Io.writeSome(&context, 1, "abc", 0);
    const pipeline = written.letValue(ReadBack, .{ .context = &context, .buffer = &buffer });
    try t.expectEqual(3, (try pipeline.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqualStrings("abc", buffer[0..3]);
    try t.expectEqual(ex.io.ReadSome(*MockIo), Io.ReadSome);
    try t.expectEqual(Io.ReadSome, ex.meta.ReturnOf(Io.readSome, .{ *MockIo, i32, []u8, u64 }));
    try t.expectEqual(Io.ReadSome, ex.meta.ReturnOf(ex.io.readSome, .{ *MockIo, i32, []u8, u64 }));
}

test "I/O named types match every constructor without running I/O" {
    const Io = ex.io.For(*ex.IoUring);
    const M = ex.meta;
    try t.expectEqual(Io.ReadSome, M.ReturnOf(ex.io.readSome, .{ *ex.IoUring, i32, []u8, u64 }));
    try t.expectEqual(Io.WriteSome, M.ReturnOf(ex.io.writeSome, .{ *ex.IoUring, i32, []const u8, u64 }));
    try t.expectEqual(Io.Recv, M.ReturnOf(ex.io.recv, .{ *ex.IoUring, i32, []u8, u32 }));
    try t.expectEqual(Io.Send, M.ReturnOf(ex.io.send, .{ *ex.IoUring, i32, []const u8, u32 }));
    try t.expectEqual(Io.OpenAt, M.ReturnOf(ex.io.openAt, .{ *ex.IoUring, i32, [:0]const u8, u32, u32 }));
    try t.expectEqual(Io.Close, M.ReturnOf(ex.io.close, .{ *ex.IoUring, i32 }));
    try t.expectEqual(Io.Fsync, M.ReturnOf(ex.io.fsync, .{ *ex.IoUring, i32 }));
    try t.expectEqual(Io.SleepFor, M.ReturnOf(ex.io.sleepFor, .{ *ex.IoUring, u64 }));
    try t.expectEqual(Io.Accept, M.ReturnOf(ex.io.accept, .{ *ex.IoUring, i32, u32 }));
    try t.expectEqual(Io.Connect, M.ReturnOf(ex.io.connect, .{ *ex.IoUring, i32, *const std.posix.sockaddr, std.posix.socklen_t }));
    try t.expectEqual(Io.ScheduleNop, M.ReturnOf(ex.IoUring.Scheduler.scheduleNop, .{ex.IoUring.Scheduler}));
}

test "preconnection methods pair with named sender and source types" {
    const pc = ex.net.preconnection(.{}, ex.net.framing.byteStream(.{}));
    const P = @TypeOf(pc);
    const DatagramPc = @TypeOf(ex.net.preconnection(.{ .transport = .datagram }, ex.net.framing.datagram(.{})));
    inline for (.{ *MockIo, *ex.IoUring }) |Context| {
        const Stream = P.ConnectionView(Context);
        const Listener = P.ListenerView(Context);
        try t.expectEqual(P.Resolve(Context), @TypeOf(pc.resolve(@as(Context, undefined), .{})));
        try t.expectEqual(P.Listen(Context), @TypeOf(pc.listen(@as(Context, undefined), .{})));
        try t.expectEqual(P.Initiate(Context), @TypeOf(pc.initiate(@as(Context, undefined), .{})));
        try t.expectEqual(P.ListenInto(Context), @TypeOf(pc.listenInto(@as(Context, undefined), @as(*P.Listener(Context), undefined), .{})));
        try t.expectEqual(P.InitiateInto(Context), @TypeOf(pc.initiateInto(@as(Context, undefined), @as(*P.Connection(Context), undefined), .{})));
        try expectNamedMethod(Listener, "acceptPending", .{Listener});
        try expectNamedMethod(Listener, "accept", .{Listener});
        try expectNamedMethod(Listener, "acceptInto", .{ Listener, *P.Connection(Context) });
        try expectNamedMethod(Listener.Pending, "open", .{Listener.Pending});
        try expectNamedMethod(Listener.Pending, "openInto", .{ Listener.Pending, *P.Connection(Context) });
        try expectNamedMethod(Stream, "receive", .{ Stream, []u8, ex.net.ReceiveOptions });
        try expectNamedMethod(Stream, "send", .{ Stream, []const u8, ex.net.MessageContext });
        try expectNamedMethod(Stream, "messages", .{ Stream, ex.net.ReceiveOptions });
        try expectNamedMethod(Stream, "shutdownWrite", .{Stream});
        try t.expect(!@hasDecl(DatagramPc.ConnectionView(Context), "shutdownWrite"));
        try t.expect(!@hasDecl(DatagramPc.ListenerView(Context), "accept"));
        try t.expect(!@hasDecl(DatagramPc.ListenerView(Context), "acceptPending"));
    }
    inline for (.{ "dial", "dialRaw", "dialHost", "listen", "withListener", "serve", "Serve", "ServeWith", "ServeOptions", "serveOn", "bindDatagram", "TcpStreamView", "preconnectionFor", "MessageSlot", "ReceiveResult" }) |name| {
        try t.expect(!@hasDecl(ex.net, name));
    }
}

test "meta helpers describe operations and do not execute factories" {
    const Probe = struct {
        pub fn getEnv(_: *@This()) ex.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(_: *@This(), _: *const ex.Values(.{i64})) void {}
        pub fn setError(_: *@This(), _: anyerror) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    const Factory = struct {
        fn forbidden(_: i64) ex.Just(.{i64}) {
            @panic("type query executed a function");
        }
    };
    const S = ex.meta.ReturnOf(Factory.forbidden, .{i64});
    try t.expectEqual(ex.Just(.{i64}), S);
    try t.expectEqual(ex.Values(.{i64}), ex.meta.ValuesOf(S));
    try t.expectEqual(S.Operation(*Probe), ex.meta.OperationOf(S, *Probe));
    const result: ex.meta.WaitResult(S) = ex.just(.{42}).syncWait(.{ .allocator = std.testing.allocator });
    try t.expectEqual(42, (try result).?[0]);
}

test "callbacks handle empty and multi-value completion tuples" {
    const Zero = struct {
        pub fn call(_: @This()) i64 {
            return 0;
        }
    };
    const Sum3 = struct {
        pub fn call(_: @This(), a: anytype, b: anytype, c: anytype) i64 {
            return a + b + c;
        }
    };
    try t.expectEqual(0, (try ex.just(.{}).then(Zero, .{}).syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(42, (try ex.just(.{ 20, 21, 1 }).then(Sum3, .{}).syncWait(.{ .allocator = std.testing.allocator })).?[0]);
}

fn expectNamedMethod(comptime Namespace: type, comptime method: []const u8, comptime args: anytype) !void {
    const name = comptime [_]u8{std.ascii.toUpper(method[0])} ++ method[1..];
    try t.expectEqual(@field(Namespace, name), ex.meta.ReturnOf(@field(Namespace, method), args));
}

test "resource view methods have named result types" {
    const C = *MockIo;
    const File = ex.fs.FileView(C);
    const Dir = ex.fs.DirView(C);

    inline for (.{ "readSome", "readExact" }) |name|
        try expectNamedMethod(File, name, .{ File, []u8 });
    inline for (.{ "writeSome", "writeAll" }) |name|
        try expectNamedMethod(File, name, .{ File, []const u8 });
    inline for (.{ "readAt", "readExactAt" }) |name|
        try expectNamedMethod(File, name, .{ File, []u8, u64 });
    inline for (.{ "writeAt", "writeAllAt" }) |name|
        try expectNamedMethod(File, name, .{ File, []const u8, u64 });
    inline for (.{ "fsync", "readable", "writable" }) |name|
        try expectNamedMethod(File, name, .{File});

    try expectNamedMethod(Dir, "statAt", .{ Dir, [:0]const u8, ex.fs.StatOptions });
    try expectNamedMethod(Dir, "renameAt", .{ Dir, [:0]const u8, Dir, [:0]const u8, u32 });
    try expectNamedMethod(Dir, "unlinkAt", .{ Dir, [:0]const u8, u32 });
    try expectNamedMethod(Dir, "fsync", .{Dir});
    try expectNamedMethod(Dir, "entries", .{ Dir, ex.fs.EntriesOptions });
    inline for (.{ ex.fs.File(C), ex.fs.Dir(C) }) |Owner|
        try expectNamedMethod(Owner, "close", .{*Owner});
}

test "free resource constructors and pipelines return public sender types" {
    const C = *MockIo;
    const pc = ex.net.preconnection(.{}, ex.net.framing.byteStream(.{}));
    const P = @TypeOf(pc);
    const Stream = P.ConnectionView(C);
    const Dir = ex.fs.DirView(C);
    const Use = struct {
        pub fn call(_: @This(), _: anytype) ex.Just(.{}) {
            return ex.just(.{});
        }
    };

    try t.expectEqual(ex.CountingScope.Join, @TypeOf(@as(*ex.CountingScope, undefined).join()));
    try t.expectEqual(ex.fs.Open(C), @TypeOf(ex.fs.open(@as(C, undefined), ex.fs.cwd, ".", .{})));
    try t.expectEqual(ex.fs.OpenDir(C), @TypeOf(ex.fs.openDir(@as(C, undefined), @as(Dir, undefined), ".")));
    try t.expectEqual(ex.fs.OpenFile(C), @TypeOf(ex.fs.openFile(@as(C, undefined), ex.fs.cwd, ".", .{})));
    try t.expectEqual(ex.pipe.Open(C), @TypeOf(ex.pipe.open(@as(C, undefined), .{})));
    try t.expectEqual(ex.sync.OpenChannel(u32), @TypeOf(ex.sync.channel(u32, .{ .capacity = 4 })));
    const chunks: Stream.Messages = undefined;
    const pipeline = ex.sender(chunks, ex.pipe.identity(), ex.sink.push(Use, .{}));
    try t.expectEqual(ex.Pipeline(Stream.Messages, ex.pipe.Identity, ex.sink.Push(Use, .{})), @TypeOf(pipeline));
    try t.expectEqual(ex.Port.Push(Use, .{}), ex.sink.Push(Use, .{}));
}

test "poll, copy, timer and synchronization methods have public result types" {
    const C = *MockIo;
    const M = ex.meta;
    const Io = ex.io.For(C);
    const Reader = ex.io.Reader(C);
    const Writer = ex.io.Writer(C);
    const Channel = ex.sync.Channel(u32);
    const Target = ex.Just(.{i64});
    const JobSpec = struct {
        pub const Values = ex.Values(.{});
        pub fn run(_: @This()) !Values {
            return .{};
        }
    };

    try expectNamedMethod(Io, "readable", .{ C, i32 });
    try expectNamedMethod(Io, "writable", .{ C, i32 });
    try expectNamedMethod(Io, "sleepUntil", .{ C, ex.time.Instant });
    try expectNamedMethod(Io, "scheduleNop", .{C});
    try expectNamedMethod(Reader, "readSome", .{ Reader, []u8 });
    try expectNamedMethod(Writer, "writeAll", .{ Writer, []const u8 });
    try t.expectEqual(ex.io.Copy(Reader, Writer), M.ReturnOf(ex.io.copy, .{ Reader, Writer, []u8, ex.io.CopyOptions }));
    try t.expectEqual(ex.pipe.Copy(Reader, Writer), M.ReturnOf(ex.pipe.copy, .{ Reader, Writer, []u8, ex.io.CopyOptions }));
    try t.expectEqual(ex.io.Readable(C), M.ReturnOf(ex.io.readable, .{ C, i32 }));
    try t.expectEqual(ex.io.Writable(C), M.ReturnOf(ex.io.writable, .{ C, i32 }));
    try t.expectEqual(ex.pipe.Readable(C), M.ReturnOf(ex.pipe.readable, .{ C, i32 }));
    try t.expectEqual(ex.pipe.Writable(C), M.ReturnOf(ex.pipe.writable, .{ C, i32 }));
    try t.expectEqual(ex.time.SleepFor(C), M.ReturnOf(ex.time.sleepFor, .{ C, u64 }));
    try t.expectEqual(ex.io.SleepUntil(C), M.ReturnOf(ex.io.sleepUntil, .{ C, ex.time.Instant }));
    try t.expectEqual(ex.time.WithDeadline(C, Target), M.ReturnOf(ex.time.withDeadline, .{ C, Target, ex.time.Instant }));
    try t.expectEqual(ex.time.WithTimeout(C, Target), M.ReturnOf(ex.time.withTimeout, .{ C, Target, u64 }));
    try t.expectEqual(Target.WithTimeout(C), @TypeOf(@as(Target, undefined).withTimeout(@as(C, undefined), 1)));
    try t.expectEqual(Target.WithDeadline(C), @TypeOf(@as(Target, undefined).withDeadline(@as(C, undefined), .{ .nanoseconds = 1 })));
    try t.expectEqual(Target.Retire, @TypeOf(@as(Target, undefined).retire()));
    try t.expectEqual(ex.Retire(Target), @TypeOf(ex.retire(@as(Target, undefined))));
    try t.expectEqual(ex.time.Ticks(C), M.ReturnOf(ex.time.ticks, .{ C, u64 }));
    try t.expectEqual(ex.io.Worker.Job(JobSpec), M.ReturnOf(ex.io.Worker.job, .{ ?*ex.io.Worker, JobSpec }));
    try expectNamedMethod(Channel, "send", .{ *Channel, u32 });
    try expectNamedMethod(Channel, "receive", .{*Channel});
    try expectNamedMethod(ex.sync.Semaphore, "acquire", .{*ex.sync.Semaphore});
    try expectNamedMethod(ex.sync.Semaphore, "acquirePermit", .{*ex.sync.Semaphore});
    try expectNamedMethod(ex.sync.Semaphore.Permit, "hold", .{ex.sync.Semaphore.Permit});
}

test "scheduler and owner sender methods have named result types" {
    inline for (.{
        ex.InlineScheduler,
        ex.TrampolineScheduler,
        ex.ThreadPool.Scheduler,
        ex.RunLoop.Scheduler,
        ex.StartScheduler,
        ex.IoUring.Scheduler,
    }) |Scheduler| {
        try expectNamedMethod(Scheduler, "schedule", .{Scheduler});
        try t.expectEqual(Scheduler.Schedule, ex.Schedule(Scheduler));
    }
    try expectNamedMethod(ex.IoUring.Scheduler, "scheduleNop", .{ex.IoUring.Scheduler});

    const S = ex.Just(.{i64});
    const Token = ex.CountingScope.Token;
    const SimpleToken = ex.SimpleCountingScope.Token;
    const Associated = S.Associated(Token);
    const Future = ex.SpawnFuture(S, Token);
    try t.expect(ex.meta.isScopeToken(Token));
    try t.expect(ex.meta.isScopeToken(SimpleToken));
    try t.expect(ex.meta.isScopeAssociation(ex.CountingScope.Association));
    try t.expect(ex.meta.isScopeAssociation(ex.SimpleCountingScope.Association));
    try t.expect(ex.meta.isSender(Associated));
    try t.expect(ex.meta.isSender(Future));
    try t.expectEqual(Token.Wrap(S), ex.meta.ReturnOf(Token.wrap, .{ Token, S }));
    try t.expectEqual(SimpleToken.Wrap(S), ex.meta.ReturnOf(SimpleToken.wrap, .{ SimpleToken, S }));
    try expectNamedMethod(S.Shared, "sender", .{S.Shared});
    try t.expectEqual(S.Shared, ex.Shared(S));
}

test "deferred upstream stages use the same type naming as fluent senders" {
    const Callback = struct {
        pub fn call(_: @This(), _: anytype) void {}
    };
    const Factory = struct {
        pub fn call(_: @This(), _: anytype) ex.Just(.{}) {
            return ex.just(.{});
        }
    };
    const Input = ex.Upstream;
    const node = ex.upstream();
    const scheduler = ex.InlineScheduler{};
    try t.expectEqual(Input, @TypeOf(node));
    try t.expectEqual(Input.Then(Callback, .{}), @TypeOf(node.then(Callback, .{})));
    try t.expectEqual(Input.UponError(Callback, .{}), @TypeOf(node.uponError(Callback, .{})));
    try t.expectEqual(Input.UponStopped(Callback, .{}), @TypeOf(node.uponStopped(Callback, .{})));
    try t.expectEqual(Input.LetValue(Factory, .{}), @TypeOf(node.letValue(Factory, .{})));
    try t.expectEqual(Input.LetError(Factory, .{}), @TypeOf(node.letError(Factory, .{})));
    try t.expectEqual(Input.LetStopped(Factory, .{}), @TypeOf(node.letStopped(Factory, .{})));
    try t.expectEqual(Input.StartsOn(ex.InlineScheduler), @TypeOf(node.startsOn(scheduler)));
    try t.expectEqual(Input.ContinuesOn(ex.InlineScheduler), @TypeOf(node.continuesOn(scheduler)));
    try t.expectEqual(Input.WithStopToken, @TypeOf(node.withStopToken(.{})));
    try t.expectEqual(Input.Retire, @TypeOf(node.retire()));
    try t.expectEqual(Input.WithTimeout(*MockIo), @TypeOf(node.withTimeout(@as(*MockIo, undefined), 1)));
    try t.expectEqual(Input.WithDeadline(*MockIo), @TypeOf(node.withDeadline(@as(*MockIo, undefined), .{ .nanoseconds = 1 })));
    try t.expectEqual(Input.Bulk(Callback, .{}), @TypeOf(node.bulk(1, Callback, .{})));
    try t.expectEqual(Input.Repeat, @TypeOf(node.repeat()));
    try t.expectEqual(Input.RepeatUntil, @TypeOf(node.repeatUntil()));

    const Empty = ex.Just(.{});
    const Flag = ex.Just(.{bool});
    try expectNamedMethod(Empty, "repeat", .{Empty});
    try expectNamedMethod(Flag, "repeatUntil", .{Flag});
    try expectNamedMethod(Empty, "withStopToken", .{ Empty, ex.StopToken });
}
