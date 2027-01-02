const std = @import("std");
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const environment = ex.protocol.environment;
const operation_contract = ex.protocol.operation;
const traits = ex.protocol.ownership;
const scheduler_contract = ex.protocol.scheduler;
const scope_contract = ex.protocol.scope;
const sender_contract = ex.protocol.sender;
const lifetime = ex.execution.cleanup;
const connections = ex.execution.connect;
const fluent = ex.execution.sender;
const t = std.testing;
// Compositions check these signatures without specializing an operation.
fn LazySenderProbe(comptime T: type) type {
    return struct {
        pub fn Operation(comptime _: type) type {
            @compileError("unexpected operation instantiation");
        }
        pub fn connectInto(_: T, _: anytype, _: anytype) void {
            unreachable;
        }
    };
}

const MockIo = @import("io.zig").Backend;

test "protocol and execution expose modules without flat aliases" {
    comptime {
        for (.{ ex.protocol, ex.execution }) |root| {
            for (@typeInfo(root).@"struct".decl_names) |name| {
                const module = @field(root, name);
                try t.expect(@TypeOf(module) == type and @typeInfo(module) == .@"struct");
                for (@typeInfo(module).@"struct".decl_names) |member| {
                    if (@hasDecl(ex, member) or @hasDecl(ex.protocol, member) or @hasDecl(ex.execution, member))
                        @compileError("unexpected flat export of " ++ name ++ "." ++ member);
                    if (root == ex.protocol and @hasDecl(ex.meta, member))
                        @compileError("protocol member exported by meta: " ++ member);
                }
            }
        }
        try t.expect(@hasDecl(ex.protocol.completion_behavior, "timing"));
        try t.expect(@hasDecl(ex.execution.connect, "connectInto"));
        try t.expect(@hasDecl(ex, "just") and @hasDecl(ex, "whenAll"));
    }
}

test "sender queries check declarations without instantiating operation bodies" {
    const Shell = struct {
        pub const Values = ex.Values(.{});
    };
    const BadOperation = struct {
        pub const Values = Shell.Values;
        pub fn Operation() void {}
        pub const connectInto = LazySenderProbe(@This()).connectInto;
    };
    const BadConnect = struct {
        pub const Values = Shell.Values;
        pub const Operation = LazySenderProbe(@This()).Operation;
        pub fn connectInto() void {}
    };
    const MissingMethods = struct {
        pub const Values = Shell.Values;
        pub const Operation = LazySenderProbe(@This()).Operation;
        pub const connectInto = LazySenderProbe(@This()).connectInto;
        pub const can_clone = true;
        pub const getCompletionScheduler = false;
        pub const submit = false;
    };
    comptime {
        for (.{ Shell, BadOperation, BadConnect }) |T| {
            try t.expect(!sender_contract.isSender(T));
            try t.expect(!sender_contract.isSender(fluent.Sender(T)));
        }
        try t.expect(sender_contract.isSender(MissingMethods));
        try t.expect(!sender_contract.isCloneable(fluent.Sender(MissingMethods)));
        try t.expect(!scheduler_contract.hasCompletionScheduler(MissingMethods));
        try t.expect(!scheduler_contract.hasSubmit(MissingMethods));
    }
}

test "operation queries distinguish absent hooks, malformed declarations and sender results" {
    const Plain = struct {
        pub const deinit = null;
        pub fn start(_: *@This()) void {}
    };
    const Broken = struct {
        pub const deinit = false;
        pub fn reset(_: *@This()) ex.Just(.{bool}) {
            unreachable;
        }
        pub fn start(_: *@This()) void {}
    };
    const Valid = struct {
        pub fn start(_: *@This()) void {}
        pub fn reset(_: *@This()) void {}
        pub fn deinit(_: *@This()) ex.Just(.{}) {
            return ex.just(.{});
        }
    };
    comptime {
        try t.expect(operation_contract.isOperation(Plain));
        try t.expect(!operation_contract.hasDeinit(Plain));
        try t.expect(!operation_contract.isOperation(Broken));
        try t.expect(!operation_contract.hasDeinit(Broken));
        try t.expect(!operation_contract.hasReset(Broken));
        try t.expect(operation_contract.isOperation(Valid));
        try t.expect(operation_contract.hasReset(Valid));
        try t.expect(operation_contract.hasDeinit(Valid));
        try t.expect(sender_contract.isSender(lifetime.DeinitResult(Valid)));
    }
}

test "a value-only sender does not require setStopped" {
    const Receiver = struct {
        received: bool = false,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{};
        }
        pub fn setValue(self: *@This(), result: error{}!ex.Values(.{})) void {
            _ = result catch unreachable;
            self.received = true;
        }
    };
    try t.expectEqual(@sizeOf(*Receiver), @sizeOf(ex.execution.receiver.Receiver(ex.Values(.{}), *Receiver)));
    var receiver: Receiver = .{};
    var sender = ex.just(.{});
    var connection: connections.Connection(@TypeOf(sender), *Receiver) = undefined;
    connections.connectInto(&connection, &sender, &receiver);
    defer lifetime.cleanupOperation(&connection);
    connection.start();
    try t.expect(receiver.received);
}

test "I/O and framing queries resolve their own extension points" {
    comptime {
        const io = ex.io.protocol;
        try t.expect(!@hasDecl(io, "Backend") and !@hasDecl(io, "RequestOf") and !@hasDecl(io, "Cancellation"));
        try t.expectEqual(ex.io.ReadSome(*MockIo), io.ReadSomeOf(ex.io.Reader(*MockIo)));
        try t.expectEqual(ex.io.WriteAll(*MockIo), io.WriteAllOf(ex.io.Writer(*MockIo)));
        const net = ex.net.protocol;
        const Stream = ex.net.framing.LengthPrefixed;
        const Datagram = ex.net.framing.Datagram;
        try t.expectEqual(Stream.Decoder, net.Decoder(Stream));
        try t.expectEqual(void, net.Decoder(Datagram));
        try t.expectEqual([]const u8, net.Outgoing(Datagram));
        try t.expect(!net.hasCustomEncoder(Stream));
    }
}

test "timing, affinity and topology follow the actual child environment" {
    const Unannotated = @import("support.zig").AwaitStop;
    const Dependent = struct {
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub fn timing(comptime E: type) behavior.Timing {
                return if (E == environment.UnstoppableEnv) .synchronous else .unknown;
            }
            pub fn affinity(comptime E: type) behavior.Affinity {
                return if (E == environment.UnstoppableEnv) .same_thread else .unknown;
            }
            pub fn topology(comptime E: type) behavior.Topology {
                return if (E == environment.UnstoppableEnv) .static else .dynamic;
            }
        };
    };
    const Async = struct {
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .asynchronous;
        };
    };
    comptime {
        const Plain = fluent.Sender(Unannotated);
        try t.expectEqual(behavior.Timing.unknown, behavior.timing(Plain, environment.Env));
        try t.expectEqual(behavior.Affinity.unknown, behavior.affinity(Plain, environment.Env));
        try t.expectEqual(behavior.Topology.static, behavior.topology(Plain, environment.Env));
        try t.expectEqual(.unknown, behavior.timing(fluent.Sender(Dependent), void));
        try t.expectEqual(.unknown, behavior.affinity(fluent.Sender(Dependent), void));
        try t.expectEqual(.dynamic, behavior.topology(fluent.Sender(Dependent), void));
        try t.expect(behavior.isInline(ex.Unstoppable(Dependent), environment.Env));
        try t.expectEqual(.static, behavior.topology(ex.Unstoppable(Dependent), environment.Env));
        try t.expectEqual(.asynchronous, behavior.timing(ex.IntoVariant(Async), environment.Env));
        try t.expectEqual(.unknown, behavior.timing(fluent.Sender(Async).UnlessStopRequested, environment.Env));
        try t.expectEqual(.asynchronous, behavior.timing(fluent.Sender(Async).UnlessStopRequested, environment.UnstoppableEnv));
        try t.expect(behavior.isInline(@TypeOf(makeWork(7)), void));
        try t.expect(behavior.isInline(@TypeOf(makeNumber(1).letValue(makeNumber, .{})), environment.Env));
        const Mixed = ex.WhenAll(.{ ex.Just(.{}), Async });
        try t.expectEqual(.unknown, behavior.timing(Mixed, environment.Env));
        try t.expectEqual(.unknown, behavior.affinity(Mixed, environment.Env));
        try t.expect(behavior.isInline(ex.WhenAll(.{ ex.Just(.{}), ex.ReadEnv }), environment.Env));
    }
}

test "a property query does not instantiate unrelated sender hooks" {
    const TimingOnly = struct {
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .synchronous;
            pub fn affinity(comptime _: type) behavior.Affinity {
                @compileError("unexpected affinity query");
            }
            pub fn topology(comptime _: type) behavior.Topology {
                @compileError("unexpected topology query");
            }
        };
        fn discard() void {}
    };
    const ContextOnly = struct {
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const affinity: behavior.Affinity = .same_context;
            pub const topology = TimingOnly.CompletionBehavior.topology;
            pub fn timing(comptime _: type) behavior.Timing {
                @compileError("unexpected timing query");
            }
        };
    };
    const TopologyOnly = struct {
        pub const Operation = LazySenderProbe(@This()).Operation;
        pub const connectInto = LazySenderProbe(@This()).connectInto;
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const topology: behavior.Topology = .dynamic;
            pub const timing = ContextOnly.CompletionBehavior.timing;
            pub const affinity = TimingOnly.CompletionBehavior.affinity;
        };
    };
    comptime {
        const Mapped = fluent.Sender(TimingOnly).Then(TimingOnly.discard, .{});
        try t.expectEqual(.synchronous, behavior.timing(Mapped, environment.Env));
        try t.expect(behavior.isInline(ex.WhenAll(.{ Mapped, Mapped }), environment.Env));
        try t.expect(behavior.preservesContext(ex.IntoVariant(ContextOnly), environment.Env));
        const Steps = ex.Sequence(.{ ex.Just(.{}), fluent.Sender(TopologyOnly) });
        try t.expectEqual(.dynamic, behavior.topology(Steps, environment.Env));
        try t.expectEqual(.dynamic, behavior.topology(ex.Retire(Steps), void));
        const Group = ex.WhenAll(.{ fluent.Sender(TopologyOnly), ex.Just(.{}) });
        try t.expectEqual(.static, behavior.topology(Group, environment.Env));
    }
}

test "completion behavior forwards a namespace without evaluating unrelated constants" {
    const Source = struct {
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .synchronous;
            pub const affinity = @compileError("unexpected affinity evaluation");
        };
        fn discard() void {}
    };
    comptime {
        const Mapped = fluent.Sender(Source).Then(Source.discard, .{});
        try t.expectEqual(Source.CompletionBehavior, behavior.CompletionBehaviorOf(Mapped));
        try t.expectEqual(.synchronous, behavior.timing(Mapped, environment.Env));
        try t.expectEqual(.static, behavior.topology(Mapped, void));
        try t.expect(!behavior.ChannelOf(ex.Just(.{}), void, .err).reachable);
        try t.expect(!@hasDecl(ex.meta, "timing"));
        try t.expect(!@hasDecl(ex.meta, "CompletionBehaviorOf"));
    }
}

test "RunLoop schedule may reject inline" {
    var loop: ex.RunLoop = .{};
    loop.finish();
    const scheduled = loop.getScheduler().schedule();
    try t.expectEqual(.unknown, behavior.timing(@TypeOf(scheduled), environment.Env));
    try t.expectError(error.SchedulerStopped, scheduled.syncWait(.{}));
}

test "meta.canError reads the outer result type at compile time" {
    const E = error{Rejected};
    const Callbacks = struct {
        fn ok() !void {}
        fn fail() !void {
            return error.Rejected;
        }
    };
    comptime {
        for (.{ void, u32, error{}, error{}!u32, @TypeOf(Callbacks.ok()), ex.Values(.{E!u32}) }) |T| {
            try t.expect(!ex.meta.canError(T));
        }
        for (.{ E, E!void, anyerror, anyerror!u32, @TypeOf(Callbacks.fail()) }) |T| {
            try t.expect(ex.meta.canError(T));
        }
        try t.expectEqual(E, ex.meta.ErrorSet(E!u32));
    }
}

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
    const nothing: ex.WhenAll(.{ ex.Just(.{}), ex.Just(.{}) }) = ex.whenAll(.{ empty, empty });
    try t.expect((try nothing.syncWait(.{ .allocator = std.testing.allocator })) != null);
}

test "scheduler entry points name the same types" {
    const scheduler: ex.InlineScheduler = .{};
    const scheduled: ex.Schedule(ex.InlineScheduler) = scheduler.schedule();
    try t.expectEqual(@TypeOf(scheduled), @TypeOf(ex.schedule(scheduler)));
    try t.expectEqual(@TypeOf(scheduled), @TypeOf(fluent.asSender(scheduled)));
    try t.expectEqual(@TypeOf(scheduled), fluent.Sender(@TypeOf(scheduled)));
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
    try t.expectEqual(u16, sender_contract.ValueOf(@TypeOf(small)));
    try t.expectEqual(i64, sender_contract.ValueOf(@TypeOf(big)));
    try t.expectEqual(42, (try small.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(42, (try big.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(u16, ex.protocol.callback.CallResult(Twice, ex.Values(.{u16})));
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

test "I/O namespace specializes both type and value APIs for a context" {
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
    try t.expectEqual(ex.IoUring.Scheduler, scheduler_contract.CompletionScheduler(Io.ReadSome));
    try t.expect(!scheduler_contract.hasCompletionScheduler(ex.io.ReadSome(*MockIo)));
    // Empty exact transfers may succeed inline on a remote submitting thread.
    try t.expect(!scheduler_contract.hasCompletionScheduler(Io.ReadExact));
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

test "preconnection methods pair with named sender types" {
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
        try expectNamedMethod(Stream, "receiveInto", .{ Stream, []u8, ex.net.ReceiveOptions });
        try expectNamedMethod(Stream, "receive", .{ Stream, ex.net.ReceiveOptions });
        try t.expect(traits.containsOwned(Stream.Receive.Values));
        try t.expect(!traits.containsOwned(Stream.ReceiveInto.Values));
        try expectNamedMethod(Stream, "send", .{ Stream, []const u8, ex.net.MessageContext });
        try expectNamedMethod(Stream, "shutdownWrite", .{Stream});
        try t.expect(!@hasDecl(DatagramPc.ConnectionView(Context), "shutdownWrite"));
        try t.expect(!@hasDecl(DatagramPc.ListenerView(Context), "accept"));
        try t.expect(!@hasDecl(DatagramPc.ListenerView(Context), "acceptPending"));
    }
    inline for (.{ "dial", "dialRaw", "dialHost", "listen", "withListener", "serve", "Serve", "ServeWith", "ServeOptions", "serveOn", "bindDatagram", "TcpStreamView", "preconnectionFor", "MessageSlot", "ReceiveResult" }) |name| {
        try t.expect(!@hasDecl(ex.net, name));
    }
}

test "protocol queries describe operations and do not execute factories" {
    const Probe = struct {
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = std.testing.allocator };
        }
        pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{i64})) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    const Factory = struct {
        fn forbidden(_: i64) ex.Just(.{i64}) {
            @panic("type query executed a function");
        }
    };
    const S = ex.meta.ReturnOf(Factory.forbidden, .{i64});
    try t.expectEqual(ex.Just(.{i64}), S);
    try t.expectEqual(ex.Values(.{i64}), sender_contract.ValuesOf(S));
    try t.expectEqual(S.Operation(*Probe), operation_contract.OperationOf(S, *Probe));
    const result: sender_contract.WaitResult(S) = ex.just(.{42}).syncWait(.{ .allocator = std.testing.allocator });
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

test "free resource constructors return public sender types" {
    const C = *MockIo;
    const pc = ex.net.preconnection(.{}, ex.net.framing.byteStream(.{}));
    const P = @TypeOf(pc);
    const Stream = P.ConnectionView(C);
    const Dir = ex.fs.DirView(C);

    try t.expectEqual(ex.CountingScope.Join, @TypeOf(@as(*ex.CountingScope, undefined).join()));
    try t.expectEqual(ex.fs.Open(C), @TypeOf(ex.fs.open(@as(C, undefined), ex.fs.cwd, ".", .{})));
    try t.expectEqual(ex.fs.OpenDir(C), @TypeOf(ex.fs.openDir(@as(C, undefined), @as(Dir, undefined), ".")));
    try t.expectEqual(ex.fs.OpenFile(C), @TypeOf(ex.fs.openFile(@as(C, undefined), ex.fs.cwd, ".", .{})));
    try t.expectEqual(ex.io.pipe.Open(C), @TypeOf(ex.io.pipe.open(@as(C, undefined), .{})));
    try t.expectEqual(ex.sync.OpenChannel(u32), @TypeOf(ex.sync.channel(u32, .{ .capacity = 4 })));
    try t.expectEqual(Stream.Receive, @TypeOf(@as(Stream, undefined).receive(.{})));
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
    try t.expectEqual(ex.io.pipe.Copy(Reader, Writer), M.ReturnOf(ex.io.pipe.copy, .{ Reader, Writer, []u8, ex.io.CopyOptions }));
    try t.expectEqual(ex.io.Readable(C), M.ReturnOf(ex.io.readable, .{ C, i32 }));
    try t.expectEqual(ex.io.Writable(C), M.ReturnOf(ex.io.writable, .{ C, i32 }));
    try t.expectEqual(ex.io.pipe.Readable(C), M.ReturnOf(ex.io.pipe.readable, .{ C, i32 }));
    try t.expectEqual(ex.io.pipe.Writable(C), M.ReturnOf(ex.io.pipe.writable, .{ C, i32 }));
    try t.expectEqual(ex.time.SleepFor(C), M.ReturnOf(ex.time.sleepFor, .{ C, u64 }));
    try t.expectEqual(ex.io.SleepUntil(C), M.ReturnOf(ex.io.sleepUntil, .{ C, ex.time.Instant }));
    try t.expectEqual(ex.time.WithDeadline(C, Target), M.ReturnOf(ex.time.withDeadline, .{ C, Target, ex.time.Instant }));
    try t.expectEqual(ex.time.WithTimeout(C, Target), M.ReturnOf(ex.time.withTimeout, .{ C, Target, u64 }));
    try t.expectEqual(Target.WithTimeout(C), @TypeOf(@as(Target, undefined).withTimeout(@as(C, undefined), 1)));
    try t.expectEqual(Target.WithDeadline(C), @TypeOf(@as(Target, undefined).withDeadline(@as(C, undefined), .{ .nanoseconds = 1 })));
    try t.expectEqual(Target.Retire, @TypeOf(@as(Target, undefined).retire()));
    try t.expectEqual(ex.Retire(Target), @TypeOf(ex.retire(@as(Target, undefined))));
    try t.expectEqual(ex.time.Timer(C), M.ReturnOf(ex.time.timer, .{ C, u64 }));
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
    try t.expect(scope_contract.isScopeToken(Token));
    try t.expect(scope_contract.isScopeToken(SimpleToken));
    try t.expect(scope_contract.isScopeAssociation(ex.CountingScope.Association));
    try t.expect(scope_contract.isScopeAssociation(ex.SimpleCountingScope.Association));
    try t.expect(sender_contract.isSender(Associated));
    try t.expect(sender_contract.isSender(Future));
    try t.expectEqual(Token.Wrap(S), ex.meta.ReturnOf(Token.wrap, .{ Token, S }));
    try t.expectEqual(SimpleToken.Wrap(S), ex.meta.ReturnOf(SimpleToken.wrap, .{ SimpleToken, S }));
    try expectNamedMethod(S.Shared, "sender", .{S.Shared});
    try t.expectEqual(S.Shared, ex.Shared(S));
}

test "transparent adaptors forward each property and alternatives keep common guarantees" {
    const ContextBound = struct {
        pub const Operation = LazySenderProbe(@This()).Operation;
        pub const connectInto = LazySenderProbe(@This()).connectInto;
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .deferred;
            pub const affinity: behavior.Affinity = .same_context;
            pub const topology: behavior.Topology = .dynamic;
        };
        fn discard() void {}
    };
    const Async = struct {
        pub const Operation = LazySenderProbe(@This()).Operation;
        pub const connectInto = LazySenderProbe(@This()).connectInto;
        pub const Values = ex.Values(.{});
        pub const CompletionBehavior = struct {
            pub const timing: behavior.Timing = .asynchronous;
            pub const affinity: behavior.Affinity = .same_context;
        };
    };
    comptime {
        const Bound = fluent.Sender(ContextBound);
        const Transformed = Bound.Then(ContextBound.discard, .{});
        try t.expectEqual(ContextBound.CompletionBehavior, behavior.CompletionBehaviorOf(Transformed));
        try t.expectEqual(Bound.CompletionBehavior, Transformed.CompletionBehavior);
        try t.expectEqual(ContextBound.CompletionBehavior.timing, behavior.timing(Transformed, environment.Env));
        try t.expectEqual(ContextBound.CompletionBehavior.affinity, behavior.affinity(Transformed, environment.Env));
        try t.expectEqual(ContextBound.CompletionBehavior.topology, behavior.topology(Transformed, environment.Env));
        try t.expect(!behavior.isInline(Transformed, environment.Env));
        try t.expectEqual(Transformed, ex.Affine(Transformed));
        const Early = Transformed.UnlessStopRequested;
        try t.expectEqual(.unknown, behavior.timing(Early, environment.Env));
        try t.expectEqual(.same_context, behavior.affinity(Early, environment.Env));
        try t.expectEqual(.dynamic, behavior.topology(Early, environment.Env));
        const Choice = ex.VariantSender(union(enum) { first: Bound, second: fluent.Sender(Async) });
        try t.expectEqual(.asynchronous, behavior.timing(Choice, environment.Env));
        try t.expectEqual(.same_context, behavior.affinity(Choice, environment.Env));
        try t.expectEqual(.dynamic, behavior.topology(Choice, environment.Env));
        const Hop = ex.StartsOn(ex.TrampolineScheduler, ex.Just(.{}));
        try t.expectEqual(.unknown, behavior.timing(Hop, environment.Env));
        try t.expectEqual(.same_thread, behavior.affinity(Hop, environment.Env));
        try t.expect(!behavior.isInline(Hop, environment.Env));
        try t.expect(!behavior.preservesContext(Hop, environment.Env));
        const TwoHops = ex.StartsOn(ex.InlineScheduler, Bound);
        try t.expectEqual(.unknown, behavior.timing(TwoHops, environment.Env));
        try t.expectEqual(.asynchronous, behavior.ChannelOf(TwoHops, environment.Env, .value).timing);
        try t.expectEqual(.asynchronous, behavior.timing(TwoHops, environment.UnstoppableEnv));
        try t.expectEqual(.same_context, behavior.affinity(TwoHops, environment.Env));
        try t.expectEqual(.unknown, behavior.affinity(ex.StartsOn(ex.TrampolineScheduler, Bound), environment.Env));
    }
}

test "topology is local to each scope and fixed fan-out stays static" {
    const Body = struct {
        fn run(_: ex.AsyncScopeToken) void {}
        fn discard() void {}
    };
    comptime {
        const topology = behavior.topology;
        const scope = ex.LetAsyncScope(ex.Just(.{}), Body.run, .{});
        const scoped = scope.Then(Body.discard, .{});
        const unannotated = @import("support.zig").AwaitStop;
        try t.expectEqual(.dynamic, topology(scoped, void));
        try t.expectEqual(.dynamic, topology(ex.Retire(scoped), environment.Env));
        try t.expectEqual(.dynamic, topology(ex.WithStopToken(scoped), environment.Env));
        try t.expectEqual(.static, topology(ex.WithStopToken(ex.Just(.{})), environment.Env));
        try t.expect(behavior.isInline(ex.WithStopToken(ex.Just(.{})), environment.UnstoppableEnv));
        try t.expectEqual(.dynamic, topology(ex.Sequence(.{ unannotated, scoped }), environment.Env));
        try t.expectEqual(.dynamic, topology(ex.StartsOn(ex.RunLoop.Scheduler, scoped), environment.Env));
        try t.expectEqual(.dynamic, topology(ex.ContinuesOn(scoped, ex.InlineScheduler), environment.Env));
        try t.expectEqual(.static, topology(ex.Repeat(scope), environment.Env));
        try t.expectEqual(.static, topology(ex.WhenAll(.{ scope, unannotated }), environment.Env));
        try t.expectEqual(.static, topology(ex.WhenAny(ex.Values(.{ scope, unannotated })), environment.Env));
        try t.expectEqual(.static, topology(@TypeOf(makeNumber(1).letValue(makeNumber, .{})), environment.Env));
    }
}

test "repeat stores a cancellation slot only for stoppable, potentially suspending static rounds" {
    const Probe = struct {
        pub fn getEnv(_: *@This()) environment.Env {
            unreachable;
        }
        pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{})) void {}
        pub fn setStopped(_: *@This()) void {}
        fn body(_: ex.AsyncScopeToken) void {}
    };
    const UnstoppableProbe = struct {
        pub fn getEnv(_: *@This()) environment.UnstoppableEnv {
            unreachable;
        }
        pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{})) void {}
        pub fn setStopped(_: *@This()) void {}
    };
    comptime {
        const Fixed = ex.Repeat(ex.io.SleepFor(*MockIo));
        const Dynamic = ex.Repeat(ex.LetAsyncScope(ex.Just(.{}), Probe.body, .{}));
        const Inline = ex.Repeat(ex.Just(.{}));
        try t.expect(@sizeOf(@FieldType(Fixed.Operation(*Probe), "cancel_slot")) > 0);
        try t.expectEqual(void, @FieldType(Inline.Operation(*Probe), "cancel_slot"));
        try t.expectEqual(void, @FieldType(Dynamic.Operation(*Probe), "cancel_slot"));
        try t.expectEqual(void, @FieldType(Fixed.Operation(*UnstoppableProbe), "cancel_slot"));
    }
}
