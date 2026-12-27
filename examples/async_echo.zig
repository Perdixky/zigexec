//! TCP echo server built directly from acceptPending, letAsyncScope and spawn.
const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;
const support = @import("echo_support.zig");

const QueueOptions = struct {
    allocator: std.mem.Allocator,
    peak: ?*std.atomic.Value(usize),
    capacity: usize,
    pool: ?*net.BufferPool,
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

fn reply(stream: anytype, item: @TypeOf(stream).Borrowed) ex.VariantSender(Round(@TypeOf(stream).Send)) {
    const Step = Round(@TypeOf(stream).Send);
    const frame = item.frame() orelse return ex.variantSender(Step{ .eof = ex.just(true) });
    return ex.variantSender(Step{ .work = stream.send(frame.payload, .{}).then(more, .{}) });
}

fn echoStream(stream: anytype) ex.Sequence(.{
    @TypeOf(stream).Receive.LetValue(reply, .{@TypeOf(stream)}).RepeatUntil,
    @TypeOf(stream).ShutdownWrite,
}) {
    const echo = stream.receive(.{}).letValue(reply, .{stream}).repeatUntil();
    return ex.sequence(.{ echo, stream.shutdownWrite() });
}

fn queuedEcho(options: QueueOptions, stream: anytype) ex.Sequence(.{
    ex.sync.OpenChannel(@TypeOf(stream).OwnedMessage).LetValue(echoPair, .{ @TypeOf(stream), QueueOptions }),
    @TypeOf(stream).ShutdownWrite,
}) {
    const session = ex.sync.channel(@TypeOf(stream).OwnedMessage, .{
        .capacity = options.capacity,
        .allocator = options.allocator,
        .peak_occupancy = options.peak,
    }).letValue(echoPair, .{ stream, options });
    return ex.sequence(.{ session, stream.shutdownWrite() });
}

fn Queued(comptime Stream: type) type {
    return struct {
        const Owned = Stream.OwnedMessage;
        const Queue = ex.sync.ChannelView(Owned);
        const Producer = Queue.Producer;
        fn enqueue(producer: Producer, borrow: Owned.Borrow) Producer.AsyncPush {
            return producer.asyncPush(borrow.item);
        }
        const Push = Round(Owned.Hold.LetValue(enqueue, .{Producer}));
        fn copy(options: QueueOptions, producer: Producer, item: Stream.Borrowed) !ex.VariantSender(Push) {
            const frame = item.frame() orelse return ex.variantSender(Push{ .eof = ex.just(true) });
            const owned = if (options.pool) |pool| try Owned.initFromPool(pool, frame) else try Owned.init(options.allocator, frame);
            const push = owned.hold().letValue(enqueue, .{producer});
            return ex.variantSender(Push{ .work = push.then(more, .{}) });
        }
        fn close(producer: Producer) void {
            producer.close();
        }
        fn write(stream: Stream, borrow: Owned.Borrow) Stream.Send {
            return stream.send(borrow.item.frame.payload, .{});
        }
        fn sendOne(stream: Stream, item: Owned) Owned.Hold.LetValue(write, .{Stream}) {
            return item.hold().letValue(write, .{stream});
        }
        fn drained(err: anyerror) !void {
            if (err != error.ChannelClosed) return err;
        }
        // Only this session's two endpoints should dispatch inline.
        const Local = struct { start_scheduler: ex.StartScheduler = .init(ex.InlineScheduler{}) };
        const Pair = ex.WhenAll(.{
            Stream.Receive.LetValue(copy, .{ QueueOptions, Producer }).RepeatUntil.Then(close, .{Producer}),
            Queue.Consumer.AsyncPop.LetValue(sendOne, .{Stream}).Repeat.UponError(drained, .{}),
        }).WriteEnv(Local);
    };
}

fn echoPair(stream: anytype, options: QueueOptions, queue: anytype) Queued(@TypeOf(stream)).Pair {
    const Q = Queued(@TypeOf(stream));
    const producer = queue.producer();
    return ex.whenAll(.{
        stream.receive(.{}).letValue(Q.copy, .{ options, producer }).repeatUntil().then(Q.close, .{producer}),
        queue.consumer().asyncPop().letValue(Q.sendOne, .{stream}).repeat().uponError(Q.drained, .{}),
    }).writeEnv(Q.Local{});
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

fn announce(listener: anytype) !@TypeOf(listener) {
    const address = try listener.localEndpoint();
    std.debug.print("listening on 127.0.0.1:{d}\n", .{address.ipv4.port});
    return listener;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var options = (try support.Options.parse(init.args)) orelse return;
    var metrics: support.Metrics = .{};
    const allocator = if (options.measure_pipeline) metrics.allocator() else std.heap.page_allocator;
    // The pool outlives all session queues and their outstanding leases.
    var pool = net.BufferPool.init(allocator, .{
        .max_per_class = 512,
        .max_cached_bytes = 4 * 1024 * 1024,
    });
    defer pool.deinit();
    const queue_options: QueueOptions = .{
        .allocator = allocator,
        .peak = if (options.measure_pipeline) &metrics.peak_queue else null,
        .capacity = options.queue_capacity,
        .pool = if (options.pooled) &pool else null,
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

    const env: ex.Env = .{ .allocator = queue_options.allocator };
    const pool_ptr: ?*ex.IoUring.ProvidedBufferPool = if (pool) |*p| p else null;
    if (options.queued) {
        try runServer(context, pc, options.*, env, pool_ptr, queuedEcho, .{queue_options});
    } else {
        try runServer(context, pc, options.*, env, pool_ptr, echoStream, .{});
    }
}

fn runServer(
    context: *ex.IoUring,
    pc: anytype,
    options: support.Options,
    env: ex.Env,
    pool: ?*ex.IoUring.ProvidedBufferPool,
    comptime Echo: anytype,
    echo_args: anytype,
) !void {
    const EchoArgs = @TypeOf(echo_args);

    const Spawn = struct {
        pool: ?*ex.IoUring.ProvidedBufferPool,
        echo_args: EchoArgs,
        sessions: ex.AsyncScopeToken,

        pub fn call(self: @This(), acquired: ex.sync.Semaphore.Permit, accepted: anytype) !void {
            var permit = acquired;
            var pending = accepted;
            pending.setReceivePool(self.pool);

            var session = permit.move().hold()
                .letValue(pending.move().open(), .{})
                .letValue(Echo, self.echo_args)
                .uponError(printError, .{});
            errdefer ex.discardSender(&session);
            try self.sessions.spawn(session);
        }
    };
    var permits = try ex.sync.Semaphore.init(options.max_connections, options.max_connections);
    var remaining = options.max_sessions;

    const AcceptLoop = struct {
        pool: ?*ex.IoUring.ProvidedBufferPool = null,
        echo_args: EchoArgs,
        permits: *ex.sync.Semaphore = undefined,
        remaining: *?usize = undefined,

        pub fn call(self: @This(), sessions: ex.AsyncScopeToken, listener: anytype) ex.Sequence(.{
            ex.sync.Semaphore.AcquireOwnedPermit,
            @TypeOf(listener).AcceptOwned,
        })
            .Then(Spawn, .{})
            .Then(reachedSessionLimit, .{*?usize})
            .UponError(printTransientAcceptError, .{})
            .RepeatUntil {
            return ex.sequence(.{
                self.permits.acquireOwnedPermit(),
                listener.acceptOwned(),
            })
                .then(Spawn, .{ self.pool, self.echo_args, sessions })
                .then(reachedSessionLimit, .{self.remaining})
                .uponError(printTransientAcceptError, .{})
                .repeatUntil();
        }
    };
    _ = try pc.listen(context, options.listen)
        .then(announce, .{})
        .letAsyncScope(AcceptLoop, .{
            .pool = pool,
            .echo_args = echo_args,
            .permits = &permits,
            .remaining = &remaining,
        })
        .syncWait(env);
}

fn reachedSessionLimit(remaining: *?usize) bool {
    if (remaining.*) |*count| {
        count.* -= 1;
        return count.* == 0;
    }
    return false;
}
