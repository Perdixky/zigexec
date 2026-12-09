const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;
const Endpoint = net.Endpoint;
const t = std.testing;

fn done(sender: anytype) !void {
    try t.expect((try sender.syncWait(.{ .allocator = t.allocator })) != null);
}

test "preconnection stream publishes into stable owners and frames receive" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const format = net.framing.lengthPrefixed(.{ .max_message_bytes = 64 });
    const listening = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    const P = @TypeOf(listening);
    var listener: P.Listener = .{};
    try done(listening.listen(context, &listener, .{}));
    defer done(listener.close()) catch unreachable;
    try t.expectError(error.ResourceBusy, done(listening.listen(context, &listener, .{})));
    const connecting = net.preconnection(.{ .remote = .{ .address = try listener.localEndpoint() }, .security = .plaintext }, format);
    var client: P.Connection = .{};
    try done(connecting.initiate(context, &client, .{}));
    defer done(client.close()) catch unreachable;
    var server: P.Connection = .{};
    try done(listener.view().accept(&server));
    defer done(server.close()) catch unreachable;
    try done(client.view().send("Hello", .{}));
    try done(client.view().send("", .{}));
    try done(client.view().shutdownWrite());
    var short: @TypeOf(server.view()).Slot = .{ .storage = &.{} };
    try t.expectError(error.MessageBufferTooSmall, server.view().receive(&short, .{}).syncWait(.{}));
    var buffer: [16]u8 = undefined;
    var slot: @TypeOf(server.view()).Slot = .{ .storage = &buffer };
    try t.expectEqual(net.ReceiveResult.message, (try server.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("Hello", slot.message.payload);
    try t.expectEqual(net.ReceiveResult.message, (try server.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("", slot.message.payload);
    try t.expectEqual(net.ReceiveResult.eof, (try server.view().receive(&slot, .{}).syncWait(.{})).?[0]);
}

test "unconnected datagrams distinguish truncation from an empty message" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const pc = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .transport = .datagram, .security = .plaintext }, net.framing.datagram(.{}));
    var a: @TypeOf(pc).Listener = .{};
    var b: @TypeOf(pc).Listener = .{};
    try done(pc.listen(context, &a, .{}));
    defer done(a.close()) catch unreachable;
    try done(pc.listen(context, &b, .{}));
    defer done(b.close()) catch unreachable;
    try done(a.view().send("long", .{ .peer = try b.localEndpoint() }));
    try done(a.view().send("", .{ .peer = try b.localEndpoint() }));
    var buffer: [2]u8 = undefined;
    var slot: @TypeOf(b.view()).Slot = .{ .storage = &buffer };
    _ = try b.view().receive(&slot, .{}).syncWait(.{});
    try t.expect(slot.message.context.truncated);
    try t.expectEqualStrings("lo", slot.message.payload);
    const peer = slot.message.context.peer.?;
    _ = try b.view().receive(&slot, .{}).syncWait(.{});
    try t.expect(!slot.message.context.truncated);
    try t.expectEqualStrings("", slot.message.payload);
    try done(b.view().send("ok", .{ .peer = peer }));
    _ = try a.view().receive(&slot, .{}).syncWait(.{});
    try t.expectEqualStrings("ok", slot.message.payload);
}

test "partial frames retain the message id across receive calls" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var fds: [2]i32 = undefined;
    const linux = std.os.linux;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    const framer = net.framing.lengthPrefixed(.{ .max_message_bytes = 4 });
    const Owner = @TypeOf(net.preconnection(.{}, framer)).Connection;
    var a: Owner = .{};
    var b: Owner = .{};
    try a.reserve();
    try b.reserve();
    a.install(context, fds[0], framer, t.allocator, null, true);
    b.install(context, fds[1], framer, t.allocator, null, true);
    defer done(a.close()) catch unreachable;
    defer done(b.close()) catch unreachable;
    try done(a.view().send("ab", .{ .message_id = 4, .total_bytes = 4, .end_of_message = false }));
    try t.expectError(error.ResourceBusy, done(a.view().send("z", .{})));
    var bytes: [4]u8 = undefined;
    var slot: Owner.MessageSlot = .{ .storage = &bytes };
    try t.expectEqual(net.ReceiveResult.fragment, (try b.view().receive(&slot, .{ .partial = true }).syncWait(.{})).?[0]);
    try t.expectEqualStrings("ab", slot.message.payload);
    try t.expect(!slot.message.context.end_of_message);
    const id = slot.message.context.message_id.?;
    try done(a.view().send("cd", .{ .message_id = 4 }));
    try t.expectEqual(net.ReceiveResult.fragment, (try b.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("cd", slot.message.payload);
    try t.expectEqual(id, slot.message.context.message_id.?);
    try t.expect(slot.message.context.end_of_message);
    try t.expectError(error.MessageTooBig, done(a.view().send("12345", .{})));
    try done(a.view().send("next", .{}));
    try t.expectEqual(net.ReceiveResult.message, (try b.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("next", slot.message.payload);
}

test "early acknowledgement preserves the suffix across all receive modes" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const framer = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 64 });
    const Owner = @TypeOf(net.preconnection(.{}, framer)).Connection;
    const Pool = ex.IoUring.ProvidedBufferPool;
    const Init = struct {
        context: *ex.IoUring,
        multi: bool,
        pub fn call(self: @This()) !Pool {
            return Pool.init(t.allocator, self.context, 11, 1, self.multi);
        }
    };
    const Retire = struct {
        pool: *Pool,
        pub fn call(self: @This()) void {
            self.pool.deinit();
        }
    };
    const TakeOne = struct {
        pub fn call(_: @This(), frame: Owner.Frame) !void {
            try t.expectEqualStrings("ab", frame.payload);
            return error.TookOne;
        }
    };
    for ([_]?bool{ null, false, true }) |multi| {
        var fds: [2]i32 = undefined;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[1]);
        var owner: Owner = .{};
        try owner.reserve();
        owner.install(context, fds[0], framer, t.allocator, null, true);
        var pool: ?Pool = if (multi) |enabled| (try context.getScheduler().schedule().then(Init, .{ context, enabled }).syncWait(.{})).?[0] else null;
        defer if (pool) |*value| done(context.getScheduler().schedule().then(Retire, .{value})) catch unreachable;
        defer done(owner.close()) catch unreachable;
        if (pool) |*value| owner.setReceivePool(value);
        const wire = "\x02ab\x00\x03xyz";
        try t.expectEqual(wire.len, linux.write(fds[1], wire, wire.len));
        _ = linux.shutdown(fds[1], linux.SHUT.WR);
        try t.expectError(error.TookOne, owner.view().messages(.{}).transformEach(ex.upstream().then(TakeOne, .{})).ignoreAllValues().syncWait(.{}));
        var bytes: [8]u8 = undefined;
        var slot: Owner.MessageSlot = .{ .storage = &bytes };
        try t.expectEqual(net.ReceiveResult.message, (try owner.view().receive(&slot, .{}).syncWait(.{})).?[0]);
        try t.expectEqualStrings("", slot.message.payload);
        try t.expectEqual(net.ReceiveResult.message, (try owner.view().receive(&slot, .{}).syncWait(.{})).?[0]);
        try t.expectEqualStrings("xyz", slot.message.payload);
        try t.expectEqual(net.ReceiveResult.eof, (try owner.view().receive(&slot, .{}).syncWait(.{})).?[0]);
    }
}

test "byte-stream reader and writer share connection state with io.copy" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const linux = std.os.linux;
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.byteStream(.{});
    const Owner = @TypeOf(net.preconnection(.{}, format)).Connection;
    var connection: Owner = .{};
    try connection.reserve();
    connection.install(context, fds[0], format, t.allocator, null, true);
    defer done(connection.close()) catch unreachable;
    try t.expectEqual(6, linux.write(fds[1], "abcdef", 6));
    _ = linux.shutdown(fds[1], linux.SHUT.WR);
    const view = connection.view();
    var scratch: [2]u8 = undefined;
    try t.expectEqual(4, (try ex.io.copy(view.reader(), view.writer(), &scratch, .{ .max_bytes = 4 }).syncWait(.{})).?[0]);
    var slot: Owner.MessageSlot = .{ .storage = &scratch };
    try t.expectEqual(net.ReceiveResult.fragment, (try view.receive(&slot, .{}).syncWait(.{})).?[0]);
    try t.expectEqualStrings("ef", slot.message.payload);
    var echoed: [4]u8 = undefined;
    _ = try ex.io.recvExact(context, fds[1], &echoed).syncWait(.{});
    try t.expectEqualStrings("abcd", &echoed);
}

test "Unix datagrams preserve abstract names and reply to independent peers" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const linux = std.os.linux;
    const format = net.framing.datagram(.{});
    const P = @TypeOf(net.preconnection(.{}, format));
    var sockets: [3]P.Listener = @splat(.{});
    var opened: usize = 0;
    defer for (sockets[0..opened]) |*socket| done(socket.close()) catch unreachable;
    for (&sockets, 0..) |*bound, i| {
        var name: [64]u8 = undefined;
        const endpoint = try Endpoint.unixAbstract(try std.fmt.bufPrint(&name, "zigexec-udp-{d}\x00{d}", .{ linux.getpid(), i }));
        const pc = net.preconnection(.{ .local = endpoint, .transport = .datagram, .security = .plaintext }, format);
        try done(pc.listen(context, bound, .{}));
        opened += 1;
        try t.expectEqualDeep(endpoint.address, try bound.localEndpoint());
    }
    const sink = sockets[0].view();
    var buffer: [2]u8 = undefined;
    var slot: P.Listener.View.Slot = .{ .storage = &buffer };
    for (sockets[1..]) |*sender| {
        try done(sender.view().send("hi", .{ .peer = try sink.localEndpoint() }));
    }
    for (0..2) |_| {
        _ = try sink.receive(&slot, .{}).syncWait(.{});
        try t.expectEqualStrings("hi", slot.message.payload);
        try done(sink.send("ok", .{ .peer = slot.message.context.peer.? }));
    }
    for (sockets[1..]) |*sender| {
        _ = try sender.view().receive(&slot, .{}).syncWait(.{});
        try t.expectEqualStrings("ok", slot.message.payload);
    }
}

test "unsupported security and transport constraints fail without reserving outputs" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const remote = Endpoint.ip4(.{ 127, 0, 0, 1 }, 1);
    const datagram = net.preconnection(.{ .remote = remote, .transport = .datagram }, net.framing.datagram(.{}));
    var udp: @TypeOf(datagram).Connection = .{};
    try t.expectError(error.UnsupportedSecurityTransport, done(datagram.initiate(context, &udp, .{})));
    try t.expectError(error.ResourceClosed, done(udp.close()));
    const contradictory = net.preconnection(.{ .remote = remote, .security = .plaintext, .reliable = .prohibit }, net.framing.byteStream(.{}));
    var stream: @TypeOf(contradictory).Connection = .{};
    try t.expectError(error.ConflictingTransportRequirements, done(contradictory.initiate(context, &stream, .{})));
    if (!net.tls_available) {
        const secure = net.preconnection(.{ .remote = remote }, net.framing.byteStream(.{}));
        try t.expectError(error.TlsUnavailable, done(secure.initiate(context, &stream, .{})));
    }
    try t.expectError(error.ResourceClosed, done(stream.close()));
}

test "complete selected frames need no connection allocations" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const linux = std.os.linux;
    const Pool = ex.IoUring.ProvidedBufferPool;
    const InitPool = struct {
        context: *ex.IoUring,
        pub fn call(self: @This()) !Pool {
            return Pool.init(t.allocator, self.context, 17, 1, false);
        }
    };
    const RetirePool = struct {
        pool: *Pool,
        pub fn call(self: @This()) void {
            self.pool.deinit();
        }
    };
    var pool = (try context.getScheduler().schedule().then(InitPool, .{context}).syncWait(.{})).?[0];
    defer done(context.getScheduler().schedule().then(RetirePool, .{&pool})) catch unreachable;
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 16 });
    const Owner = @TypeOf(net.preconnection(.{}, format)).Connection;
    var connection: Owner = .{};
    var allocations = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try connection.reserve();
    connection.install(context, fds[0], format, allocations.allocator(), null, true);
    defer done(connection.close()) catch unreachable;
    connection.setReceivePool(&pool);
    const wire = "\x02ab\x00\x02cd";
    try t.expectEqual(wire.len, linux.write(fds[1], wire, wire.len));
    _ = linux.shutdown(fds[1], linux.SHUT.WR);
    const Count = struct {
        count: *usize,
        pub fn call(self: @This(), frame: Owner.Frame) !void {
            const expected = [_][]const u8{ "ab", "", "cd" };
            try t.expectEqualStrings(expected[self.count.*], frame.payload);
            self.count.* += 1;
        }
    };
    var count: usize = 0;
    try done(connection.view().messages(.{}).transformEach(ex.upstream().then(Count, .{&count})).ignoreAllValues());
    try t.expectEqual(3, count);
    try t.expectEqual(0, allocations.allocations);
    try t.expectEqual(0, pool.borrowed_slots);
    try t.expectEqual(1, pool.peak_borrowed_slots);
}

test "a custom framer can encode a typed message and return metadata" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const Framer = struct {
        const Self = @This();
        pub const Outgoing = struct { tag: u8, payload: [2]u8 };
        pub const Metadata = u8;
        pub const transport: net.framing.Transport = .reliable_stream;
        pub const Decoder = struct {
            pub fn decode(_: *@This(), _: Self, input: []const u8, _: net.framing.DecodeOptions) !net.framing.Progress(Metadata) {
                if (input.len < 3) return .{ .need_input = 3 - input.len };
                return .{ .message = .{ .consumed = 3, .payload = input[1..3], .metadata = input[0] } };
            }
            pub fn eof(_: *const @This(), buffered: usize) !void {
                if (buffered != 0) return error.IncompleteMessage;
            }
        };
        pub fn validate(_: Self) !void {}
        pub fn readSize(_: Self) usize {
            return 3;
        }
        pub const limit = readSize;
        pub fn encodeMessage(_: Self, outgoing: *const Outgoing, _: net.MessageContext) !net.framing.EncodedMessage {
            var header: net.framing.Encoded = .{ .prefix_len = 1 };
            header.prefix[0] = outgoing.tag;
            return .{ .header = header, .payload = &outgoing.payload };
        }
    };
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    const Owner = @TypeOf(net.preconnection(.{}, Framer{})).Connection;
    var client: Owner = .{};
    var server: Owner = .{};
    try client.reserve();
    try server.reserve();
    client.install(context, fds[0], Framer{}, t.allocator, null, true);
    server.install(context, fds[1], Framer{}, t.allocator, null, true);
    defer done(client.close()) catch unreachable;
    defer done(server.close()) catch unreachable;
    try done(client.view().send(.{ .tag = 7, .payload = "ok".* }, .{}));
    var storage: [2]u8 = undefined;
    var slot: Owner.MessageSlot = .{ .storage = &storage };
    _ = try server.view().receive(&slot, .{}).syncWait(.{});
    try t.expectEqual(7, slot.message.metadata);
    try t.expectEqualStrings("ok", slot.message.payload);
}

test "IPv6 accepts numeric and named interface zones" {
    const named = try net.Address.parse("fe80::1%lo", 443);
    try t.expect(named.ipv6.scope_id != 0);
    var literal: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&literal, "fe80::1%{d}", .{named.ipv6.scope_id});
    try t.expectEqualDeep(named, try net.Address.parse(text, 443));
    const encoded = try named.encode();
    try t.expectEqualDeep(named, try net.Address.decode(&encoded));
}
