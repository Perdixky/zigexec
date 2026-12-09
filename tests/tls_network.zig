const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;
const t = std.testing;
const format = net.framing.lengthPrefixed(.{ .max_message_bytes = 64 });
const P = @TypeOf(net.preconnection(.{}, format));
const Owner = P.Connection;

fn done(sender: anytype) !void {
    try t.expect((try sender.syncWait(.{ .allocator = std.heap.page_allocator })) != null);
}

fn startAccept(listener: *P.Listener, owner: *Owner, result: *AcceptResult) void {
    result.status = done(listener.view().accept(owner));
}

const AcceptResult = struct { status: anyerror!void = {} };

fn handshake(
    context: *ex.IoUring,
    listener: *P.Listener,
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
    const initiated = done(pc.initiate(context, &client, .{ .worker = worker, .deadline = ex.time.Instant.now().add(2 * std.time.ns_per_s) }));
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
        var truncated_slot: Owner.MessageSlot = .{ .storage = &truncated_buffer };
        try t.expectEqual(net.ReceiveResult.message, (try server.view().receive(&truncated_slot, .{}).syncWait(.{})).?[0]);
        try t.expectError(error.TlsTruncated, server.view().receive(&truncated_slot, .{}).syncWait(.{}));
        return;
    }
    try done(client.view().shutdownWrite());
    var buffer: [64]u8 = undefined;
    var slot: Owner.MessageSlot = .{ .storage = &buffer };
    try t.expectEqual(net.ReceiveResult.message, (try server.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("secure", slot.message.payload);
    try t.expectEqual(net.ReceiveResult.eof, (try server.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try done(server.view().send("reply", .{}));
    try done(server.view().shutdownWrite());
    try t.expectEqual(net.ReceiveResult.message, (try client.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("reply", slot.message.payload);
    try t.expectEqual(net.ReceiveResult.eof, (try client.view().receive(&slot, .{}).syncWait(.{})).?[0]);
}

fn requestStop(context: *ex.IoUring, stop: *ex.StopSource) void {
    _ = ex.time.sleepFor(context, 10 * std.time.ns_per_ms).syncWait(.{}) catch unreachable;
    _ = stop.requestStop();
}

fn openEphemeralAlpnListener(context: *ex.IoUring, listener: *P.Listener, certificate: [:0]const u8, private_key: [:0]const u8) !void {
    // Construct both TlsServer and the ALPN slice on this stack frame and
    // clobber them before returning to prove SSL_CTX owns its ALPN copy.
    var alpn_buf = "zigexec/1".*;
    var server: net.TlsServer = .{ .certificate = certificate, .private_key = private_key, .alpn = &alpn_buf };
    const listen = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .{ .tls_server = &server } }, format);
    try done(listen.listen(context, listener, .{ .handshake_timeout_ns = 500 * std.time.ns_per_ms }));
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
    var listener: P.Listener = .{};
    const listen = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 0, 0, 0, 0 }, 0), .security = .{ .tls_server = &server } }, format);
    try done(listen.listen(context, &listener, .{ .handshake_timeout_ns = 500 * std.time.ns_per_ms }));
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
        var ephemeral_listener: P.Listener = .{};
        try openEphemeralAlpnListener(context, &ephemeral_listener, certificate, private_key);
        defer done(ephemeral_listener.close()) catch unreachable;
        const ephemeral_ip = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, (try ephemeral_listener.localEndpoint()).ipv4.port);
        try handshake(context, &ephemeral_listener, &worker, ephemeral_ip, .{ .tls_client = &client }, null, true);
        try handshake(context, &ephemeral_listener, &worker, ephemeral_ip, .{ .tls_client = &conflicting }, error.TlsAlpn, true);
    }
    for ([_][:0]const u8{ expired_certificate, wrong_name_certificate }) |invalid_cert| {
        const invalid_server: net.TlsServer = .{ .certificate = invalid_cert, .private_key = private_key, .alpn = "zigexec/1" };
        const setup = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .{ .tls_server = &invalid_server } }, format);
        var invalid_listener: P.Listener = .{};
        try done(setup.listen(context, &invalid_listener, .{}));
        defer done(invalid_listener.close()) catch unreachable;
        const invalid_remote = try net.Endpoint.host("localhost", (try invalid_listener.localEndpoint()).ipv4.port);
        try handshake(context, &invalid_listener, &worker, invalid_remote, .{ .tls_client = &client }, error.TlsVerification, true);
    }

    const raw = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    var idle: P.Listener = .{};
    try done(raw.listen(context, &idle, .{}));
    defer done(idle.close()) catch unreachable;
    const stalled = net.preconnection(.{ .remote = .{ .address = try idle.localEndpoint() }, .security = .{ .tls_client = &client } }, format);
    var slot: Owner = .{};
    try t.expectError(error.TimedOut, done(stalled.initiate(context, &slot, .{ .deadline = ex.time.Instant.now().add(25 * std.time.ns_per_ms) })));
    try t.expectError(error.ResourceClosed, done(slot.close()));
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    const trigger = try std.Thread.spawn(.{}, requestStop, .{ context, &stop });
    defer trigger.join();
    try t.expectEqual(null, try stalled.initiate(context, &slot, .{}).syncWait(.{ .stop_token = stop.token() }));
    try t.expectError(error.ResourceClosed, done(slot.close()));

    // Verify interrupted TLS write (WANT_WRITE) terminates the session BEFORE waking a parked reader.
    {
        const stream_format = net.framing.byteStream(.{ .chunk_bytes = 64 * 1024 });
        const SP = @TypeOf(net.preconnection(.{}, stream_format));
        var s_listener: SP.Listener = .{};
        const s_listen = net.preconnection(.{ .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .{ .tls_server = &server } }, stream_format);
        try done(s_listen.listen(context, &s_listener, .{ .handshake_timeout_ns = 2 * std.time.ns_per_s }));
        defer done(s_listener.close()) catch unreachable;
        const s_remote = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, (try s_listener.localEndpoint()).ipv4.port);
        var s_client: SP.Connection = .{};
        var s_server: SP.Connection = .{};
        const AcceptStream = struct {
            listener: *SP.Listener,
            conn: *SP.Connection,
            status: anyerror!void = {},
            fn run(self: *@This()) void {
                self.status = done(self.listener.view().accept(self.conn));
            }
        };
        var acc: AcceptStream = .{ .listener = &s_listener, .conn = &s_server };
        const t_acc = try std.Thread.spawn(.{}, AcceptStream.run, .{&acc});
        const s_dial = net.preconnection(.{ .remote = s_remote, .security = .{ .tls_client = &client } }, stream_format);
        try done(s_dial.initiate(context, &s_client, .{ .deadline = ex.time.Instant.now().add(2 * std.time.ns_per_s) }));
        t_acc.join();
        try acc.status;
        defer _ = s_client.close().syncWait(.{}) catch {};
        defer _ = s_server.close().syncWait(.{}) catch {};

        // Shrink send/recv buffers and fill pipe without reading from server until write blocks on WANT_WRITE.
        const linux = std.os.linux;
        const small: i32 = 4096;
        _ = linux.setsockopt(s_client.slot.socket.control.fd, linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&small).ptr, @sizeOf(i32));
        _ = linux.setsockopt(s_server.slot.socket.control.fd, linux.SOL.SOCKET, linux.SO.RCVBUF, std.mem.asBytes(&small).ptr, @sizeOf(i32));
        var big_buf: [512 * 1024]u8 = @splat('z');
        var write_stop: ex.StopSource = .{};
        defer write_stop.deinit();
        const WriteRunner = struct {
            view: SP.Connection.View,
            data: []const u8,
            token: ex.StopToken,
            stopped: bool = false,
            err: ?anyerror = null,
            fn run(self: *@This()) void {
                const res = self.view.send(self.data, .{}).syncWait(.{ .stop_token = self.token }) catch |e| {
                    self.err = e;
                    return;
                };
                self.stopped = res == null;
            }
        };
        const ReadRunner = struct {
            view: SP.Connection.View,
            err: ?anyerror = null,
            fn run(self: *@This()) void {
                var rbuf: [64]u8 = undefined;
                var rslot: SP.Connection.MessageSlot = .{ .storage = &rbuf };
                _ = self.view.receive(&rslot, .{}).syncWait(.{}) catch |e| {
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
        t_wr.join();
        t_rd.join();
        try t.expect(wr.stopped);
        try t.expectEqual(error.ConnectionTerminated, rd.err.?);
    }
}
