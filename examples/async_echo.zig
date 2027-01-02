//! TCP echo server built directly from acceptPending, letAsyncScope and spawn.
const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const net = ex.net;
const cleanup = ex.execution.cleanup;
const support = @import("echo_support.zig");

const QueueOptions = struct {
    allocator: std.mem.Allocator,
    peak: ?*std.atomic.Value(usize),
    capacity: usize,
};

fn more() bool {
    return false;
}

fn Round(comptime Work: type) type {
    return union(enum) {
        eof: ex.Just(.{bool}),
        work: Work.Then(more, .{}),
    };
}

fn Reply(comptime Stream: type) type {
    return struct {
        stream: Stream,
        lease: net.BufferLease = .{},
        const Step = Round(Stream.Send);

        pub fn call(self: *@This(), item: Stream.OwnedReceive) cleanup.OnDeinit(net.BufferLease.release).LetValue(ex.VariantSender(Step), .{}) {
            self.lease = item.lease;
            const step: Step = if (item.event.frame()) |frame|
                .{ .work = self.stream.send(frame.payload, .{}).then(more, .{}) }
            else
                .{ .eof = ex.just(true) };
            return cleanup.onDeinit(&self.lease, net.BufferLease.release).letValue(ex.variantSender(step), .{});
        }
    };
}

fn echoStream(stream: anytype) ex.Sequence(.{
    @TypeOf(stream).Receive.LetValue(Reply(@TypeOf(stream)), .{}).RepeatUntil,
    @TypeOf(stream).ShutdownWrite,
}) {
    const echo = stream.receive(.{}).letValue(Reply(@TypeOf(stream)), .{ .stream = stream }).repeatUntil();
    return ex.sequence(.{ echo, stream.shutdownWrite() });
}

fn queuedEcho(options: QueueOptions, stream: anytype) ex.Sequence(.{
    ex.sync.OpenChannel(@TypeOf(stream).OwnedReceive).LetValue(Queued(@TypeOf(stream)), .{}),
    @TypeOf(stream).ShutdownWrite,
}) {
    const session = ex.sync.channel(@TypeOf(stream).OwnedReceive, .{
        .capacity = options.capacity,
        .allocator = options.allocator,
        .peak_occupancy = options.peak,
    }).letValue(Queued(@TypeOf(stream)), .{ .stream = stream });
    return ex.sequence(.{ session, stream.shutdownWrite() });
}

fn Queued(comptime Stream: type) type {
    return struct {
        const Owned = Stream.OwnedReceive;
        const Queue = ex.sync.Channel(Owned);
        const Producer = Queue.Producer;
        const Push = struct {
            producer: Producer,
            item: Owned = .{},
            const Step = Round(Producer.AsyncPush);

            pub fn call(self: *@This(), item: Owned) cleanup.OnDeinit(Owned.deinit).LetValue(ex.VariantSender(Step), .{}) {
                self.item = item;
                const step: Step = if (self.item.event == .eof)
                    .{ .eof = ex.just(true) }
                else
                    .{ .work = self.producer.asyncPush(&self.item).then(more, .{}) };
                // Admission moves the item. Cancellation leaves it with us.
                return cleanup.onDeinit(&self.item, Owned.deinit).letValue(ex.variantSender(step), .{});
            }
        };
        fn close(producer: Producer) void {
            producer.close();
        }
        const SendOne = struct {
            stream: Stream,
            lease: net.BufferLease = .{},
            pub fn call(self: *@This(), item: Owned) cleanup.OnDeinit(net.BufferLease.release).LetValue(Stream.Send, .{}) {
                self.lease = item.lease;
                const send = self.stream.send(item.event.frame().?.payload, .{});
                return cleanup.onDeinit(&self.lease, net.BufferLease.release).letValue(send, .{});
            }
        };
        fn drained(err: anyerror) !void {
            if (err != error.ChannelClosed) return err;
        }
        const Local = struct { start_scheduler: ex.StartScheduler = .init(ex.InlineScheduler{}) };
        const Pair = ex.WhenAll(.{
            Stream.Receive.LetValue(Push, .{}).RepeatUntil.Then(close, .{Producer}),
            Queue.Consumer.AsyncPop.LetValue(SendOne, .{}).Repeat.UponError(drained, .{}),
        }).WriteEnv(Local);

        stream: Stream,
        queue: Queue = undefined,
        pub fn call(self: *@This(), queue: Queue) cleanup.OnDeinit(Queue.deinit).LetValue(Pair, .{}) {
            self.queue = queue;
            const producer = self.queue.producer();
            const pair = ex.whenAll(.{
                self.stream.receive(.{}).letValue(Push, .{ .producer = producer }).repeatUntil().then(close, .{producer}),
                self.queue.consumer().asyncPop().letValue(SendOne, .{ .stream = self.stream }).repeat().uponError(drained, .{}),
            }).writeEnv(Local{});
            return cleanup.onDeinit(&self.queue, Queue.deinit).letValue(pair, .{});
        }
    };
}

fn printError(err: anyerror) void {
    std.debug.print("session error: {s}\n", .{@errorName(err)});
}

fn printTransientAcceptError(err: anyerror) !bool {
    switch (err) {
        error.ConnectionAborted,
        error.ConnectionReset,
        error.NetworkDown,
        error.NetworkReset,
        error.NetworkUnreachable,
        error.HostDown,
        error.HostUnreachable,
        error.NoNetwork,
        error.ProtocolError,
        error.ProtocolUnavailable,
        error.Interrupted,
        => {
            std.debug.print("accept error: {s}\n", .{@errorName(err)});
            return false;
        },
        else => return err,
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const options = (try support.Options.parse(init.args)) orelse return;
    var metrics: support.Metrics = .{};
    const allocator = if (options.measure_pipeline) metrics.allocator() else support.default_allocator;
    // The pool outlives all session queues and their outstanding leases.
    var pool = net.BufferPool.init(allocator, .{
        .max_per_class = 512,
        .max_cached_bytes = 4 * 1024 * 1024,
    });
    defer pool.deinit();
    const queue_options: QueueOptions = .{
        .allocator = if (options.pooled) pool.allocator() else allocator,
        .peak = if (options.measure_pipeline) &metrics.peak_queue else null,
        .capacity = options.queue_capacity,
    };
    const context = try ex.IoUring.init(queue_options.allocator, options.ring);
    defer context.deinit();

    var no_buffers: usize = 0;
    if (options.framed) {
        try run(context, &options, queue_options, net.framing.lengthPrefixed(.{ .max_message_bytes = 1024 * 1024 }), &no_buffers);
    } else {
        try run(context, &options, queue_options, net.framing.byteStream(.{}), &no_buffers);
    }
    if (options.stats) std.debug.print("enobufs={d}\n", .{no_buffers});
    if (options.measure_pipeline) metrics.report();
}

fn run(
    context: *ex.IoUring,
    options: *const support.Options,
    queue_options: QueueOptions,
    format: anytype,
    no_buffers: *usize,
) !void {
    const pc = net.preconnection(.{
        .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, options.port),
        .security = if (options.credentials) |*credentials| .{ .tls_server = credentials } else .plaintext,
    }, format);

    var pool: ?ex.IoUring.ProvidedBufferPool = null;
    if (options.provided_buffers) |buf_opts| {
        if (options.credentials == null) {
            var created = try ex.IoUring.ProvidedBufferPool.init(
                queue_options.allocator,
                context,
                buf_opts.group,
                buf_opts.count,
                buf_opts.multishot,
            );
            created.private_buffer_limit = options.max_connections;
            pool = created;
        }
    }
    defer if (pool) |*p| {
        no_buffers.* = p.no_buffers;
        p.deinit();
    };

    const env: environment.Env = .{ .allocator = queue_options.allocator };
    const pool_ptr: ?*ex.IoUring.ProvidedBufferPool = if (pool) |*p| p else null;
    if (options.queued) {
        try runServer(context, pc, options, env, pool_ptr, queuedEcho, .{queue_options});
    } else {
        try runServer(context, pc, options, env, pool_ptr, echoStream, .{});
    }
}

fn runServer(
    context: *ex.IoUring,
    pc: anytype,
    options: *const support.Options,
    env: environment.Env,
    pool: ?*ex.IoUring.ProvidedBufferPool,
    comptime Echo: anytype,
    echo_args: anytype,
) !void {
    const EchoArgs = @TypeOf(echo_args);

    const P = @TypeOf(pc);
    const Stream = P.ConnectionView(*ex.IoUring);
    const Handle = ex.protocol.sender.ValueOf(P.Initiate(*ex.IoUring));
    const Session = struct {
        args: EchoArgs,
        connection: Handle = .{},
        const Work = @TypeOf(@call(.auto, Echo, echo_args ++ .{@as(Stream, undefined)}));
        pub fn call(self: *@This(), connection: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
            self.connection = connection;
            const work = @call(.auto, Echo, self.args ++ .{self.connection.view()});
            return cleanup.onDeinit(&self.connection, Handle.closeAsync).letValue(work, .{});
        }
    };
    const Spawn = struct {
        pool: ?*ex.IoUring.ProvidedBufferPool,
        echo_args: EchoArgs,
        sessions: ex.AsyncScopeToken,
        remaining: *?usize,
        cancel_on_last: bool,

        pub fn call(self: @This(), acquired: ex.sync.Semaphore.Permit, accepted: anytype) !bool {
            var permit = acquired;
            var pending = accepted;
            pending.setReceivePool(self.pool);
            var session = permit.move().hold()
                .letValue(pending.move().open().letValue(Session, .{ .args = self.echo_args }), .{})
                .uponError(printError, .{});
            errdefer ex.execution.cleanup.discardSender(&session);
            try self.sessions.spawn(session);
            if (self.remaining.*) |*count| {
                count.* -= 1;
                if (count.* == 0 and self.cancel_on_last) self.sessions.requestStop();
                return count.* == 0;
            }
            return false;
        }
    };

    const AcceptLoop = struct {
        pool: ?*ex.IoUring.ProvidedBufferPool,
        echo_args: EchoArgs,
        permits: *ex.sync.Semaphore,
        remaining: *?usize,
        cancel_on_last: bool,

        pub fn call(self: @This(), sessions: ex.AsyncScopeToken, listener: anytype) ex.Sequence(.{
            ex.sync.Semaphore.AcquireOwnedPermit,
            @TypeOf(listener).AcceptOwned,
        }).Then(Spawn, .{}).UponError(printTransientAcceptError, .{}).RepeatUntil {
            const spawn: Spawn = .{ .pool = self.pool, .echo_args = self.echo_args, .sessions = sessions, .remaining = self.remaining, .cancel_on_last = self.cancel_on_last };
            return ex.sequence(.{ self.permits.acquireOwnedPermit(), listener.acceptOwned() })
                .then(Spawn, spawn)
                .uponError(printTransientAcceptError, .{})
                .repeatUntil();
        }
    };
    const Serve = struct {
        const Listener = ex.protocol.sender.ValueOf(P.Listen(*ex.IoUring));
        loop: AcceptLoop,
        handle: Listener = .{},
        const Work = ex.Just(.{P.ListenerView(*ex.IoUring)}).LetAsyncScope(AcceptLoop, .{});
        pub fn call(self: *@This(), handle: Listener) !cleanup.OnDeinit(Listener.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            errdefer self.handle.deinit();
            const listener = self.handle.view();
            const address = try listener.localEndpoint();
            std.debug.print("listening on 127.0.0.1:{d}\n", .{address.ipv4.port});
            const work = ex.just(listener).letAsyncScope(AcceptLoop, self.loop);
            return cleanup.onDeinit(&self.handle, Listener.closeAsync).letValue(work, .{});
        }
    };
    var permits = try ex.sync.Semaphore.init(options.max_connections, options.max_connections);
    var remaining = options.max_sessions;
    _ = try pc.listen(context, options.listen)
        .letValue(Serve, .{ .loop = AcceptLoop{
            .permits = &permits,
            .remaining = &remaining,
            .cancel_on_last = options.cancel_on_last,
            .pool = pool,
            .echo_args = echo_args,
        } })
        .syncWait(env);
}
