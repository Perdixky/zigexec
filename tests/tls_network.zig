const std = @import("std");
const ex = @import("zigexec");
const cleanup = ex.execution.cleanup;
const environment = ex.protocol.environment;
const tokens = ex.protocol.stop_token;
const net = ex.net;
const t = std.testing;
const format = net.framing.lengthPrefixed(.{ .max_message_bytes = 64 });
const P = @TypeOf(net.preconnection(.{}, format));
const Owner = P.Connection(*ex.IoUring);
const Listener = P.Listener(*ex.IoUring);

fn done(sender: anytype) !void {
    try t.expect((try sender.syncWait(.{ .allocator = std.heap.page_allocator })) != null);
}

fn startAccept(listener: *Listener, owner: *Owner, result: *AcceptResult) void {
    defer result.completed.finish();
    result.status = done(listener.view().acceptInto(owner));
}

const AcceptResult = struct { status: anyerror!void = {}, completed: ex.RunLoop = .{} };

fn handshake(
    context: *ex.IoUring,
    listener: *Listener,
    worker: *ex.io.Worker,
    remote: net.Endpoint,
    security: net.Security,
    expected: ?anyerror,
    graceful: bool,
) !void {
    var client: Owner = .{};
    var server: Owner = .{};
    var result: AcceptResult = .{};
    const accepting = try std.Thread.spawn(.{}, startAccept, .{ listener, &server, &result });
    const pc = net.preconnection(.{ .remote = remote, .security = security }, format);
    const initiated = done(pc.initiateInto(context, &client, .{ .worker = worker, .deadline = ex.time.Instant.now().add(2 * std.time.ns_per_s) }));
    result.completed.run();
    accepting.join();
    defer _ = client.close().syncWait(.{}) catch {};
    defer _ = server.close().syncWait(.{}) catch {};
    if (expected) |failure| {
        try t.expectError(failure, initiated);
        if (result.status) |_| {} else |_| return;
        return error.UnexpectedHandshakeSuccess;
    }
    try initiated;
    try result.status;
    try done(client.view().send("secure", .{}));
    if (!graceful) {
        const linux = std.os.linux;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(client.slot.socket.control.fd, linux.SHUT.WR)));
        var truncated_buffer: [64]u8 = undefined;
        const msg = (try server.view().receiveInto(&truncated_buffer, .{}).syncWait(.{})).?[0].message;
        try t.expectEqualStrings("secure", msg.payload);
        try t.expectError(error.TlsTruncated, server.view().receiveInto(&truncated_buffer, .{}).syncWait(.{}));
        return;
    }
    try done(client.view().shutdownWrite());
    var buffer: [64]u8 = undefined;
    const msg = (try server.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("secure", msg.payload);
    try t.expectEqual(Owner.Received.eof, (try server.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0]);
    try done(server.view().send("reply", .{}));
    try done(server.view().shutdownWrite());
    const reply = (try client.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("reply", reply.payload);
    try t.expectEqual(Owner.Received.eof, (try client.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0]);
}

fn requestStop(context: *ex.IoUring, stop: *tokens.StopSource) void {
    _ = ex.time.sleepFor(context, 10 * std.time.ns_per_ms).syncWait(.{}) catch unreachable;
    _ = stop.requestStop();
}

fn openEphemeralAlpnListener(context: *ex.IoUring, listener: *Listener, certificate: [:0]const u8, private_key: [:0]const u8) !void {
    // Construct both TlsServer and the ALPN slice on this stack frame and
    // clobber them before returning to prove SSL_CTX owns its ALPN copy.
    var alpn_buf = "zigexec/1".*;
    var server: net.TlsServer = .{ .certificate = certificate, .private_key = private_key, .alpn = &alpn_buf };
    const listen = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .{ .tls_server = &server } }, format);
    try done(listen.listenInto(context, listener, .{ .handshake_timeout_ns = 500 * std.time.ns_per_ms }));
    @memset(&alpn_buf, 'X');
    server.alpn = null;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const ca = args.next() orelse return error.MissingCa;
    const certificate = args.next() orelse return error.MissingCertificate;
    const private_key = args.next() orelse return error.MissingKey;
    const expired_certificate = args.next() orelse return error.MissingExpiredCertificate;
    const wrong_name_certificate = args.next() orelse return error.MissingWrongNameCertificate;
    const try_default_trust = args.next() != null;
    const context = try ex.IoUring.init(std.heap.page_allocator, .{});
    defer context.deinit();
    var worker = try ex.io.Worker.init(std.heap.page_allocator, 1, 4);
    defer worker.deinit();
    const server: net.TlsServer = .{ .certificate = certificate, .private_key = private_key, .alpn = if (try_default_trust) null else "zigexec/1" };
    var listener: Listener = .{};
    const listen = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 0, 0, 0, 0 }, 0), .security = .{ .tls_server = &server } }, format);
    try done(listen.listenInto(context, &listener, .{ .handshake_timeout_ns = 500 * std.time.ns_per_ms }));
    defer done(listener.close()) catch unreachable;
    const bound = try listener.localEndpoint();
    const ip = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, bound.ipv4.port);
    const wrong_ip = net.Endpoint.ip4(.{ 127, 0, 0, 2 }, bound.ipv4.port);
    const hostname = try net.Endpoint.host("localhost", bound.ipv4.port);
    if (try_default_trust) {
        try handshake(context, &listener, &worker, hostname, .verified, null, true);
        return;
    }
    const client: net.TlsClient = .{ .ca_file = ca, .alpn = "zigexec/1" };
    const conflicting: net.TlsClient = .{ .ca_file = ca, .alpn = "zigexec/2" };
    try handshake(context, &listener, &worker, ip, .{ .tls_client = &client }, null, true);
    try handshake(context, &listener, &worker, hostname, .{ .tls_client = &client }, null, true);
    try handshake(context, &listener, &worker, ip, .verified, error.TlsVerification, true);
    try handshake(context, &listener, &worker, ip, .{ .tls_client = &conflicting }, error.TlsAlpn, true);
    try handshake(context, &listener, &worker, wrong_ip, .{ .tls_client = &client }, error.TlsVerification, true);
    try handshake(context, &listener, &worker, ip, .{ .tls_client = &client }, null, false);
    {
        var ephemeral_listener: Listener = .{};
        try openEphemeralAlpnListener(context, &ephemeral_listener, certificate, private_key);
        defer done(ephemeral_listener.close()) catch unreachable;
        const ephemeral_ip = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, (try ephemeral_listener.localEndpoint()).ipv4.port);
        try handshake(context, &ephemeral_listener, &worker, ephemeral_ip, .{ .tls_client = &client }, null, true);
        try handshake(context, &ephemeral_listener, &worker, ephemeral_ip, .{ .tls_client = &conflicting }, error.TlsAlpn, true);
    }
    for ([_][:0]const u8{ expired_certificate, wrong_name_certificate }) |invalid_cert| {
        const invalid_server: net.TlsServer = .{ .certificate = invalid_cert, .private_key = private_key, .alpn = "zigexec/1" };
        const setup = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .{ .tls_server = &invalid_server } }, format);
        var invalid_listener: Listener = .{};
        try done(setup.listenInto(context, &invalid_listener, .{}));
        defer done(invalid_listener.close()) catch unreachable;
        const invalid_remote = try net.Endpoint.host("localhost", (try invalid_listener.localEndpoint()).ipv4.port);
        try handshake(context, &invalid_listener, &worker, invalid_remote, .{ .tls_client = &client }, error.TlsVerification, true);
    }

    const raw = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    var idle: Listener = .{};
    try done(raw.listenInto(context, &idle, .{}));
    defer done(idle.close()) catch unreachable;
    const stalled = net.preconnection(.{ .remote = .{ .address = try idle.localEndpoint() }, .security = .{ .tls_client = &client } }, format);
    var slot: Owner = .{};
    try t.expectError(error.TimedOut, done(stalled.initiateInto(context, &slot, .{ .deadline = ex.time.Instant.now().add(25 * std.time.ns_per_ms) })));
    try t.expectError(error.ResourceClosed, done(slot.close()));
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    const trigger = try std.Thread.spawn(.{}, requestStop, .{ context, &stop });
    defer trigger.join();
    try t.expectEqual(null, try stalled.initiateInto(context, &slot, .{}).syncWait(.{ .stop_token = stop.token() }));
    try t.expectError(error.ResourceClosed, done(slot.close()));

    // Verify interrupted TLS write (WANT_WRITE) terminates the session BEFORE waking a parked reader.
    {
        const stream_format = net.framing.byteStream(.{ .chunk_bytes = 64 * 1024 });
        const SP = @TypeOf(net.preconnection(.{}, stream_format));
        var s_listener: SP.Listener(*ex.IoUring) = .{};
        const s_listen = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .{ .tls_server = &server } }, stream_format);
        try done(s_listen.listenInto(context, &s_listener, .{ .handshake_timeout_ns = 2 * std.time.ns_per_s }));
        defer done(s_listener.close()) catch unreachable;
        const s_remote = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, (try s_listener.localEndpoint()).ipv4.port);
        var s_client: SP.Connection(*ex.IoUring) = .{};
        var s_server: SP.Connection(*ex.IoUring) = .{};
        const AcceptStream = struct {
            listener: *SP.Listener(*ex.IoUring),
            conn: *SP.Connection(*ex.IoUring),
            status: anyerror!void = {},
            completed: ex.RunLoop = .{},
            fn run(self: *@This()) void {
                defer self.completed.finish();
                self.status = done(self.listener.view().acceptInto(self.conn));
            }
        };
        var acc: AcceptStream = .{ .listener = &s_listener, .conn = &s_server };
        const t_acc = try std.Thread.spawn(.{}, AcceptStream.run, .{&acc});
        const s_dial = net.preconnection(.{ .remote = s_remote, .security = .{ .tls_client = &client } }, stream_format);
        const dial_result = done(s_dial.initiateInto(context, &s_client, .{ .deadline = ex.time.Instant.now().add(2 * std.time.ns_per_s) }));
        acc.completed.run();
        t_acc.join();
        try dial_result;
        try acc.status;
        defer _ = s_client.close().syncWait(.{}) catch {};
        defer _ = s_server.close().syncWait(.{}) catch {};

        // Shrink send/recv buffers and fill pipe without reading from server until write blocks on WANT_WRITE.
        const linux = std.os.linux;
        const small: i32 = 4096;
        _ = linux.setsockopt(s_client.slot.socket.control.fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&small).ptr, @sizeOf(i32));
        _ = linux.setsockopt(s_server.slot.socket.control.fd, linux.SOL.SOCKET, linux.SO.RCVBUF, std.mem.asBytes(&small).ptr, @sizeOf(i32));
        var big_buf: [512 * 1024]u8 = @splat('z');
        var write_stop: tokens.StopSource = .{};
        defer write_stop.deinit();
        const WriteRunner = struct {
            view: SP.ConnectionView(*ex.IoUring),
            data: []const u8,
            token: tokens.StopToken,
            stopped: bool = false,
            err: ?anyerror = null,
            completed: ex.RunLoop = .{},
            fn run(self: *@This()) void {
                defer self.completed.finish();
                const res = self.view.send(self.data, .{}).syncWait(.{ .stop_token = self.token }) catch |e| {
                    self.err = e;
                    return;
                };
                self.stopped = res == null;
            }
        };
        const ReadRunner = struct {
            view: SP.ConnectionView(*ex.IoUring),
            err: ?anyerror = null,
            completed: ex.RunLoop = .{},
            fn run(self: *@This()) void {
                defer self.completed.finish();
                var rbuf: [64]u8 = undefined;
                _ = self.view.receiveInto(&rbuf, .{}).syncWait(.{}) catch |e| {
                    self.err = e;
                    return;
                };
            }
        };
        var wr: WriteRunner = .{ .view = s_client.view(), .data = &big_buf, .token = write_stop.token() };
        var rd: ReadRunner = .{ .view = s_client.view() };
        const t_wr = try std.Thread.spawn(.{}, WriteRunner.run, .{&wr});
        _ = try ex.time.sleepFor(context, 30 * std.time.ns_per_ms).syncWait(.{});
        const t_rd = try std.Thread.spawn(.{}, ReadRunner.run, .{&rd});
        _ = try ex.time.sleepFor(context, 30 * std.time.ns_per_ms).syncWait(.{});
        _ = write_stop.requestStop();
        wr.completed.run();
        rd.completed.run();
        t_wr.join();
        t_rd.join();
        try t.expect(wr.stopped);
        try t.expectEqual(error.ConnectionTerminated, rd.err.?);
    }

    // Acceptance scenario:
    // Client A connects TCP and stalls before TLS handshake; Client B connects,
    // completes TLS handshake, and receives echo; stopping the server cancels and
    // retires both A and B so syncWait returns cleanly.
    {
        const EchoServer = struct {
            server_cfg: *const net.TlsServer,
            stop: *tokens.StopSource,
            port: std.atomic.Value(u16) = .init(0),
            ready: ex.RunLoop = .{},
            a_started: ex.RunLoop = .{},
            session_starts: std.atomic.Value(usize) = .init(0),
            session_retired: std.atomic.Value(usize) = .init(0),
            failure: ?anyerror = null,
            stopped: bool = false,

            const Self = @This();
            const ListenerView = P.ListenerView(*ex.IoUring);
            const ConnView = P.ConnectionView(*ex.IoUring);

            fn onEof(err: anyerror) !void {
                if (err != error.EndOfStream) return err;
            }
            const Reply = struct {
                conn: ConnView,
                lease: net.BufferLease = undefined,
                pub fn call(self: *@This(), item: ConnView.OwnedReceive) !cleanup.OnDeinit(net.BufferLease.release).LetValue(ConnView.Send, .{}) {
                    self.lease = item.lease;
                    errdefer self.lease.release();
                    const frame = item.event.frame() orelse return error.EndOfStream;
                    return cleanup.onDeinit(&self.lease, net.BufferLease.release).letValue(self.conn.send(frame.payload, .{}), .{});
                }
            };
            const Echo = struct {
                handle: Handle = undefined,
                const Handle = ex.protocol.sender.ValueOf(P.Initiate(*ex.IoUring));
                const Body = ConnView.Receive.LetValue(Reply, .{}).Repeat.UponError(onEof, .{}).LetValue(ConnView.ShutdownWrite, .{});
                pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Body, .{}) {
                    self.handle = handle;
                    const conn = self.handle.view();
                    const body = conn.receive(.{}).letValue(Reply, .{ .conn = conn }).repeat().uponError(onEof, .{}).letValue(conn.shutdownWrite(), .{});
                    return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(body, .{});
                }
            };
            fn printError(err: anyerror) void {
                std.debug.print("session error: {s}\n", .{@errorName(err)});
            }
            fn markRetired(counter: *std.atomic.Value(usize)) void {
                _ = counter.fetchAdd(1, .release);
            }
            fn spawnOne(self: *Self, sessions: *ex.CountingScope, env: environment.Env, pending: ListenerView.Pending) !void {
                const idx = self.session_starts.fetchAdd(1, .acq_rel);
                if (idx == 0) self.a_started.finish();

                var session = pending.open()
                    .letValue(Echo, .{})
                    .retire()
                    .uponError(printError, .{})
                    .then(markRetired, .{&self.session_retired})
                    .uponStopped(markRetired, .{&self.session_retired});

                errdefer cleanup.discardSender(&session);
                try ex.spawn(session, sessions.getToken(), env);
            }
            const AcceptLoop = struct {
                service: *Self,
                sessions: *ex.CountingScope,
                env: environment.Env,
                handle: Handle = undefined,
                const Handle = ex.protocol.sender.ValueOf(P.Listen(*ex.IoUring));
                const Body = ListenerView.AcceptPending.Then(spawnOne, .{ *Self, *ex.CountingScope, environment.Env }).Repeat;
                pub fn call(self: *@This(), handle: Handle) !cleanup.OnDeinit(Handle.closeAsync).LetValue(Body, .{}) {
                    self.handle = handle;
                    errdefer self.handle.deinit();
                    const l = self.handle.view();
                    const addr = try l.localEndpoint();
                    self.service.port.store(addr.ipv4.port, .release);
                    self.service.ready.finish();
                    const body = l.acceptPending().then(spawnOne, .{ self.service, self.sessions, self.env }).repeat();
                    return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(body, .{});
                }
            };
            fn swallowJoinStopped() void {}
            fn closeAndJoin(sessions: *ex.CountingScope) ex.CountingScope.Join {
                sessions.close();
                return sessions.join();
            }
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
                return sessions.join().letValue(ex.justStopped(ex.Values(.{})), .{});
            }
            fn threadMain(self: *Self) void {
                const server_ctx = ex.IoUring.init(std.heap.page_allocator, .{}) catch |err| {
                    self.failure = err;
                    self.ready.finish();
                    return;
                };
                defer server_ctx.deinit();
                var sessions: ex.CountingScope = .{};
                defer sessions.deinit();
                const env: environment.Env = .{ .allocator = std.heap.page_allocator, .stop_token = self.stop.token() };
                const pc = net.preconnection(.{
                    .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0),
                    .security = .{ .tls_server = self.server_cfg },
                }, format);
                const result = pc.listen(server_ctx, .{ .handshake_timeout_ns = 30 * std.time.ns_per_s })
                    .letValue(AcceptLoop, .{ .service = self, .sessions = &sessions, .env = env })
                    .letValue(closeAndJoin, .{&sessions})
                    .letError(cancelAndJoinError, .{&sessions})
                    .letStopped(cancelAndJoinStopped, .{&sessions})
                    .syncWait(env) catch |err| {
                    self.failure = err;
                    self.ready.finish();
                    return;
                };
                self.stopped = result == null;
            }
        };

        const tls_cfg: net.TlsServer = .{ .certificate = certificate, .private_key = private_key };
        var server_stop: tokens.StopSource = .{};
        defer server_stop.deinit();
        var srv: EchoServer = .{ .server_cfg = &tls_cfg, .stop = &server_stop };
        const srv_thread = try std.Thread.spawn(.{}, EchoServer.threadMain, .{&srv});
        var joined = false;
        defer if (!joined) {
            _ = server_stop.requestStop();
            srv_thread.join();
        };
        srv.ready.run();
        const port = srv.port.load(.acquire);
        if (port == 0) return srv.failure orelse error.ListenerNotReady;
        const addr = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, port).address;

        // Client A: raw TCP connect, stalls indefinitely without sending TLS ClientHello.
        const linux = std.os.linux;
        const a_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(a_raw));
        const a_fd: i32 = @intCast(a_raw);
        defer _ = linux.close(a_fd);
        var a_addr = try addr.encode();
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.connect(a_fd, a_addr.ptr(), a_addr.len)));
        srv.a_started.run();

        // Client B: connects with TLS while A is stalled, exchanges echo, and stays open.
        const b_tls: net.TlsClient = .{ .ca_file = ca };
        const b_pc = net.preconnection(.{ .remote = .{ .address = addr }, .security = .{ .tls_client = &b_tls } }, format);
        var client_b: Owner = .{};
        try done(b_pc.initiateInto(context, &client_b, .{ .deadline = ex.time.Instant.now().add(2 * std.time.ns_per_s) }));
        defer _ = client_b.close().syncWait(.{}) catch {};
        try done(client_b.view().send("hello-b", .{}));
        var reply_buf: [32]u8 = undefined;
        const reply = (try client_b.view().receiveInto(&reply_buf, .{}).syncWait(.{})).?[0].message;
        try t.expectEqualStrings("hello-b", reply.payload);

        // Stop the server while A is still stalled in TLS handshake and B is still connected.
        _ = server_stop.requestStop();
        srv_thread.join();
        joined = true;
        if (srv.failure) |err| return err;
        try t.expect(srv.stopped);
        try t.expectEqual(@as(usize, 2), srv.session_starts.load(.acquire));
        try t.expectEqual(@as(usize, 2), srv.session_retired.load(.acquire));
    }
}
