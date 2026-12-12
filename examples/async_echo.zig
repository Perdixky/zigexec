//! TCP echo server built directly from acceptPending, ex.spawn, and CountingScope.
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

fn echoStream(stream: anytype) ex.Pipeline(@TypeOf(stream).Messages, ex.pipe.Map(payload, .{}), @TypeOf(stream).MessageSink)
    .LetValue(@TypeOf(stream).ShutdownWrite, .{}) {
    return ex.sender(stream.messages(.{}), ex.pipe.map(payload, .{}), stream.messageSink())
        .letValue(stream.shutdownWrite(), .{});
}

fn queuedEcho(options: QueueOptions, stream: anytype) ex.sync.OpenChannel(@TypeOf(stream).OwnedMessage)
    .LetValue(echoPair, .{ @TypeOf(stream), ?*net.BufferPool })
    .LetValue(@TypeOf(stream).ShutdownWrite, .{}) {
    return ex.sync.channel(@TypeOf(stream).OwnedMessage, .{
        .capacity = options.capacity,
        .allocator = options.allocator,
        .peak_occupancy = options.peak,
    }).letValue(echoPair, .{ stream, options.pool }).letValue(stream.shutdownWrite(), .{});
}

fn echoPair(stream: anytype, pool: ?*net.BufferPool, queue: anytype) ex.WhenAll(.{
    ex.Pipeline(@TypeOf(stream).MessagesOwned, ex.pipe.Identity, @TypeOf(queue).Writer),
    ex.Pipeline(@TypeOf(queue).Reader, ex.pipe.Map(ownedPayload, .{}), @TypeOf(stream).MessageSink),
}) {
    const source = if (pool) |p| stream.messagesOwnedWithPool(.{}, p) else stream.messagesOwned(.{});
    return ex.whenAll(.{
        ex.sender(source, ex.pipe.identity(), queue.writer()),
        ex.sender(queue.reader(), ex.pipe.map(ownedPayload, .{}), stream.messageSink()),
    });
}

fn payload(frame: anytype) []const u8 {
    return frame.payload;
}

fn ownedPayload(item: anytype) []const u8 {
    return item.frame.payload;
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
        try runServer(context, pc, options.*, env, pool_ptr, ex.upstream().letValue(queuedEcho, .{queue_options}));
    } else {
        try runServer(context, pc, options.*, env, pool_ptr, ex.upstream().letValue(echoStream, .{}));
    }
}

fn runServer(
    context: *ex.IoUring,
    pc: anytype,
    options: support.Options,
    env: ex.Env,
    pool: ?*ex.IoUring.ProvidedBufferPool,
    echo: anytype,
) !void {
    var sessions: ex.CountingScope = .{};
    defer sessions.deinit();
    var permits = try ex.sync.Semaphore.init(options.max_connections, options.max_connections);

    var remaining = options.max_sessions;
    const listening = pc.listen(context, options.listen).then(announce, .{});
    if (options.pipe_accept) {
        const accepting = ex.upstream()
            .letValue(acceptPipeline, .{ &permits, sessions.getToken(), env, pool, echo, &remaining })
            .letValue(closeAndJoin, .{&sessions})
            .letError(cancelAndJoinError, .{&sessions})
            .letStopped(cancelAndJoinStopped, .{&sessions});
        _ = try listening.letValue(accepting, .{}).syncWait(env);
    } else {
        const accepting = ex.upstream()
            .letValue(acceptWithPermit, .{&permits})
            .then(spawnSession, .{ sessions.getToken(), env, pool, echo })
            .then(reachedSessionLimit, .{&remaining})
            .uponError(printTransientAcceptError, .{})
            .repeatUntil()
            .letValue(closeAndJoin, .{&sessions})
            .letError(cancelAndJoinError, .{&sessions})
            .letStopped(cancelAndJoinStopped, .{&sessions});
        _ = try listening.letValue(accepting, .{}).syncWait(env);
    }
}

fn closeAndJoin(sessions: *ex.CountingScope) ex.CountingScope.Join {
    sessions.close();
    return sessions.join();
}

fn swallowJoinStopped() void {}

fn cancelAndJoinError(sessions: *ex.CountingScope, err: anyerror) ex.CountingScope.Join
    .UponStopped(swallowJoinStopped, .{})
    .LetValue(ex.JustError(.{}), .{}) {
    sessions.close();
    sessions.requestStop();
    return sessions.join()
        .uponStopped(swallowJoinStopped, .{})
        .letValue(ex.justError(ex.Values(.{}), err), .{});
}

fn cancelAndJoinStopped(sessions: *ex.CountingScope) ex.CountingScope.Join
    .LetValue(ex.JustStopped(.{}), .{}) {
    sessions.close();
    sessions.requestStop();
    return sessions.join()
        .letValue(ex.justStopped(ex.Values(.{})), .{});
}

const PermitTicket = ex.sync.Semaphore.PermitTicket;

fn acceptWithPermit(
    permits: *ex.sync.Semaphore,
    listener: anytype,
) ex.sync.Semaphore.AcquirePermit
    .LetValue(acceptPending, .{@TypeOf(listener)}) {
    return permits.acquirePermit().letValue(acceptPending, .{listener});
}

fn acceptPending(listener: anytype, permit: PermitTicket) @TypeOf(listener).AcceptPending
    .LetValue(acceptedTickets, .{PermitTicket}) {
    return listener.acceptPending().letValue(acceptedTickets, .{permit});
}

fn acceptedTickets(permit: PermitTicket, pending: anytype) ex.Just(.{ PermitTicket, @TypeOf(pending) }) {
    return ex.just(.{ permit, pending });
}

fn spawnSession(
    token: ex.CountingScope.Token,
    env: ex.Env,
    pool: ?*ex.IoUring.ProvidedBufferPool,
    echo: anytype,
    permit_ticket: PermitTicket,
    pending_ticket: anytype,
) !void {
    var permit = try permit_ticket.take();
    errdefer permit.release();
    var pending = try pending_ticket.take();
    errdefer pending.deinit();
    pending.setReceivePool(pool);

    const session = permit.hold()
        .letValue(pending.open(), .{})
        .letValue(echo, .{})
        .uponError(printError, .{});
    try ex.spawn(session, token, env);
}

fn reachedSessionLimit(remaining: *?usize) bool {
    if (remaining.*) |*count| {
        count.* -= 1;
        return count.* == 0;
    }
    return false;
}

fn Accept(comptime Listener: type) type {
    return struct {
        pub const Event = union(enum) {
            accepted: struct {
                permit: PermitTicket,
                pending: Listener.PendingTicket,
            },
            transient,
        };

        pub fn wrap(permit: PermitTicket, pending: Listener.PendingTicket) ?Event {
            return .{ .accepted = .{ .permit = permit, .pending = pending } };
        }

        pub fn eofOrTransient(err: anyerror) !?Event {
            if (err == error.SessionLimitReached) return null;
            _ = try printTransientAcceptError(err);
            return .transient;
        }
    };
}

fn isAccepted(event: anytype) bool {
    return event == .accepted;
}

fn checkSessionLimit(remaining: *?usize) !void {
    if (remaining.*) |count| {
        if (count == 0) return error.SessionLimitReached;
    }
}

/// Pull-port counterpart to the `repeatUntil` accept loop: stops with `null`
/// (EOF) once `remaining` hits zero, otherwise yields borrowed permit and
/// pending connection tickets directly through the pipeline.
fn acceptOne(
    permits: *ex.sync.Semaphore,
    listener: anytype,
    remaining: *?usize,
) ex.Just(.{})
    .Then(checkSessionLimit, .{*?usize})
    .LetValue(acceptWithPermit, .{ *ex.sync.Semaphore, @TypeOf(listener) })
    .Then(Accept(@TypeOf(listener)).wrap, .{})
    .UponError(Accept(@TypeOf(listener)).eofOrTransient, .{}) {
    const Scope = Accept(@TypeOf(listener));
    return ex.just(.{})
        .then(checkSessionLimit, .{remaining})
        .letValue(acceptWithPermit, .{ permits, listener })
        .then(Scope.wrap, .{})
        .uponError(Scope.eofOrTransient, .{});
}

fn acceptPipeline(
    permits: *ex.sync.Semaphore,
    token: ex.CountingScope.Token,
    env: ex.Env,
    pool: ?*ex.IoUring.ProvidedBufferPool,
    echo: anytype,
    remaining: *?usize,
    listener: anytype,
) ex.Pipeline(
    ex.source.Pull(acceptOne, .{ *ex.sync.Semaphore, @TypeOf(listener), *?usize }),
    ex.pipe.Filter(isAccepted, .{}),
    ex.sink.Push(spawnAccepted, .{ ex.CountingScope.Token, ex.Env, ?*ex.IoUring.ProvidedBufferPool, @TypeOf(echo), *?usize }),
) {
    return ex.sender(
        ex.source.pull(acceptOne, .{ permits, listener, remaining }),
        ex.pipe.filter(isAccepted, .{}),
        ex.sink.push(spawnAccepted, .{ token, env, pool, echo, remaining }),
    );
}

fn spawnAccepted(
    token: ex.CountingScope.Token,
    env: ex.Env,
    pool: ?*ex.IoUring.ProvidedBufferPool,
    echo: anytype,
    remaining: *?usize,
    event: anytype,
) !void {
    const accepted = event.accepted;
    try spawnSession(token, env, pool, echo, accepted.permit, accepted.pending);
    if (remaining.*) |*count| count.* -= 1;
}
