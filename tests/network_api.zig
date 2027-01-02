const std = @import("std");
const ex = @import("zigexec");
const cleanup = ex.execution.cleanup;
const net = ex.net;
const Endpoint = net.Endpoint;
const t = std.testing;

fn done(sender: anytype) !void {
    try t.expect((try sender.syncWait(.{ .allocator = t.allocator })) != null);
}

test "preconnection stream chains listen, initiate, and accept as pure S/R senders" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const format = net.framing.lengthPrefixed(.{ .max_message_bytes = 64 });
    const listening = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    const P = @TypeOf(listening);
    const ListenerView = P.ListenerView(*ex.IoUring);
    const ConnView = P.ConnectionView(*ex.IoUring);
    const Handle = ex.protocol.sender.ValueOf(P.Initiate(*ex.IoUring));

    const ClientFlow = struct {
        handle: Handle = undefined,
        const Work = ConnView.Send.LetValue(ConnView.Send, .{}).LetValue(ConnView.ShutdownWrite, .{});
        pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            const client = self.handle.view();
            const work = client.send("Hello", .{})
                .letValue(client.send("", .{}), .{})
                .letValue(client.shutdownWrite(), .{});
            return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
        }
    };
    const ServerFlow = struct {
        buffer: *[16]u8,
        handle: Handle = undefined,
        const Work = ConnView.ReceiveInto.LetValue(CheckFirst, .{});
        pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            const server = self.handle.view();
            const work = server.receiveInto(self.buffer, .{}).letValue(CheckFirst, .{ server, self.buffer });
            return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
        }
        const CheckFirst = struct {
            server: ConnView,
            buffer: *[16]u8,
            pub fn call(self: @This(), event: ConnView.Received) !ConnView.ReceiveInto.LetValue(CheckSecond, .{}) {
                try t.expectEqualStrings("Hello", event.message.payload);
                return self.server.receiveInto(self.buffer, .{}).letValue(CheckSecond, .{ self.server, self.buffer });
            }
        };
        const CheckSecond = struct {
            server: ConnView,
            buffer: *[16]u8,
            pub fn call(self: @This(), event: ConnView.Received) !ConnView.ReceiveInto.Then(CheckEof, .{}) {
                try t.expectEqualStrings("", event.message.payload);
                return self.server.receiveInto(self.buffer, .{}).then(CheckEof, .{});
            }
        };
        const CheckEof = struct {
            pub fn call(_: @This(), event: ConnView.Received) !void {
                try t.expectEqual(ConnView.Received.eof, event);
            }
        };
    };
    const Exchange = struct {
        context: *ex.IoUring,
        format: @TypeOf(format),
        buffer: *[16]u8,
        handle: Listener = undefined,
        const Listener = ex.protocol.sender.ValueOf(P.Listen(*ex.IoUring));
        const Work = ex.WhenAll(.{
            P.Initiate(*ex.IoUring).LetValue(ClientFlow, .{}),
            ListenerView.Accept.LetValue(ServerFlow, .{}),
        });
        pub fn call(self: *@This(), handle: Listener) !cleanup.OnDeinit(Listener.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            errdefer self.handle.deinit();
            const listener = self.handle.view();
            const dial = net.preconnection(.{ .remote = .{ .address = try listener.localEndpoint() }, .security = .plaintext }, self.format);
            const work = ex.whenAll(.{
                dial.initiate(self.context, .{}).letValue(ClientFlow, .{}),
                listener.accept().letValue(ServerFlow, .{ .buffer = self.buffer }),
            });
            return cleanup.onDeinit(&self.handle, Listener.closeAsync).letValue(work, .{});
        }
    };

    var buffer: [16]u8 = undefined;
    try done(listening.listen(context, .{}).letValue(Exchange, .{ .context = context, .format = format, .buffer = &buffer }).retire());

    // Escape hatch: external owners still work and enforce slot exclusivity + buffer-too-small retry.
    var listener: P.Listener(*ex.IoUring) = .{};
    try done(listening.listenInto(context, &listener, .{}));
    defer done(listener.close()) catch unreachable;
    try t.expectError(error.ResourceBusy, done(listening.listenInto(context, &listener, .{})));
    const connecting = net.preconnection(.{ .remote = .{ .address = try listener.localEndpoint() }, .security = .plaintext }, format);
    var client: P.Connection(*ex.IoUring) = .{};
    try done(connecting.initiateInto(context, &client, .{}));
    defer done(client.close()) catch unreachable;
    var server: P.Connection(*ex.IoUring) = .{};
    try done(listener.view().acceptInto(&server));
    defer done(server.close()) catch unreachable;
    try done(client.view().send("Hello", .{}));
    try done(client.view().shutdownWrite());
    var empty: [0]u8 = .{};
    try t.expectError(error.MessageBufferTooSmall, server.view().receiveInto(&empty, .{}).syncWait(.{}));
    const msg = (try server.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0];
    try t.expectEqualStrings("Hello", msg.message.payload);
    try t.expectEqual(ConnView.Received.eof, (try server.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0]);
}

test "receive transfers storage from the accept environment without a per-read allocator" {
    const ctx = try ex.IoUring.init(t.allocator, .{});
    defer ctx.deinit();
    const format = net.framing.byteStream(.{});
    const pc = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    const Owner = @TypeOf(pc).Connection(*ex.IoUring);
    var listener: @TypeOf(pc).Listener(*ex.IoUring) = .{};
    try done(pc.listenInto(ctx, &listener, .{}));
    defer done(listener.close()) catch unreachable;
    var client: Owner = .{};
    const dial = net.preconnection(.{ .remote = .{ .address = try listener.localEndpoint() }, .security = .plaintext }, format);
    try done(dial.initiateInto(ctx, &client, .{}));
    defer done(client.close()) catch unreachable;

    var storage = t.FailingAllocator.init(t.allocator, .{});
    var first: Owner.OwnedReceive = .{};
    defer first.deinit();
    {
        var server: Owner = .{};
        try t.expect((try listener.view().acceptInto(&server).syncWait(.{ .allocator = storage.allocator() })) != null);
        defer done(server.close()) catch unreachable;
        try done(client.view().send("a", .{}));
        var result = (try server.view().receive(.{}).retire().syncWait(.{})).?[0];
        defer result.deinit();
        first = result.move();
        try done(client.view().send("b", .{}));
        var second = (try server.view().receive(.{}).retire().syncWait(.{})).?[0];
        defer second.deinit();
        try t.expectEqualStrings("b", second.frame().?.payload);
        try t.expectEqual(2, storage.allocations);
    }
    // The operation and connection are gone. The transferred frame still owns "a".
    try t.expectEqual(1, storage.deallocations);
    try t.expectEqualStrings("a", first.frame().?.payload);
    first.deinit();
    try t.expectEqual(2, storage.deallocations);
}

test "receive reuses the connection allocator only after the last owner releases a frame" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var pool = net.BufferPool.init(t.allocator, .{});
    defer pool.deinit();
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.byteStream(.{});
    const Owner = net.Preconnection(@TypeOf(format)).Connection(*ex.IoUring);
    var owner: Owner = .{};
    try owner.adopt(context, fds[0], format, pool.allocator());
    defer done(owner.close()) catch unreachable;

    try t.expectEqual(1, linux.write(fds[1], "a", 1));
    var first = (try owner.view().receive(.{}).syncWait(.{})).?[0];
    defer first.deinit();
    for ([_][]const u8{ "b", "c" }) |payload| {
        try t.expectEqual(payload.len, linux.write(fds[1], payload.ptr, payload.len));
        var next = (try owner.view().receive(.{}).syncWait(.{})).?[0];
        defer next.deinit();
        try t.expectEqualStrings(payload, next.frame().?.payload);
        try t.expectEqualStrings("a", first.frame().?.payload);
    }
    try t.expectEqual(2, pool.allocations.load(.monotonic));
    try t.expectEqual(1, pool.reuses.load(.monotonic));
}

test "fixed listener accepts repeatedly and a full table falls back to normal descriptors" {
    const ctx = try ex.IoUring.init(t.allocator, .{ .fixed_files = 2 });
    defer ctx.deinit();
    const format = net.framing.byteStream(.{});
    const spec = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    const P = @TypeOf(spec);
    var listener: P.Listener(*ex.IoUring) = .{};
    try done(spec.listenInto(ctx, &listener, .{}));
    defer listener.discard();
    const index = listener.slot.registration.?.index;
    const dial = net.preconnection(.{ .remote = .{ .address = try listener.localEndpoint() }, .security = .plaintext }, format);
    var buf: [8]u8 = undefined;
    for (0..4) |i| {
        var client: P.Connection(*ex.IoUring) = .{};
        try done(dial.initiateInto(ctx, &client, .{}));
        defer client.discard();
        var server: P.Connection(*ex.IoUring) = .{};
        try done(listener.view().acceptInto(&server));
        defer server.discard();
        try t.expectEqual(index, listener.slot.registration.?.index);
        try t.expect(index != client.slot.registration.?.index);
        try t.expect(server.slot.registration == null);
        try done(client.view().send("x", .{}));
        try t.expectEqual(@as(usize, 1), (try server.view().reader().readSome(&buf).syncWait(.{})).?[0]);
        try t.expectEqual(@as(u8, 'x'), buf[0]);
        try done(server.view().send("y", .{}));
        try t.expectEqual(@as(usize, 1), (try client.view().reader().readSome(&buf).syncWait(.{})).?[0]);
        try t.expectEqual(@as(u8, 'y'), buf[0]);
        if (i % 2 == 0) try done(client.close()) else client.discard();
        try t.expectEqual(@as(usize, 1), ctx.fixed_files.available);
        try t.expect((try server.view().reader().readSome(&buf).syncWait(.{})).?[0] == 0);
    }
    try done(listener.close());
    try t.expectEqual(@as(usize, 2), ctx.fixed_files.available);
}

test "registered byte streams retain their slot across repeated provided-buffer receives" {
    const linux = std.os.linux;
    const ctx = try ex.IoUring.init(t.allocator, .{ .fixed_files = 1 });
    defer ctx.deinit();
    const format = net.framing.byteStream(.{});
    const Owner = net.Preconnection(@TypeOf(format)).Connection(*ex.IoUring);
    for ([_]bool{ false, true }) |multishot| {
        var pool = try ex.IoUring.ProvidedBufferPool.init(t.allocator, ctx, 27, 8, multishot);
        defer pool.deinit();
        var fds: [2]i32 = undefined;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[1]);
        var owner: Owner = .{};
        try owner.adopt(ctx, fds[0], format, t.allocator);
        defer owner.discard();
        owner.preferReceivePool(&pool);
        const Echo = struct {
            fd: i32,
            next: u8 = 1,
            pub fn call(self: *@This(), item: Owner.OwnedReceive) !bool {
                var frame = item;
                defer frame.deinit();
                try t.expectEqualSlices(u8, &.{self.next}, frame.frame().?.payload);
                if (self.next == 4) return true;
                self.next += 1;
                try t.expectEqual(1, linux.write(self.fd, @ptrCast(&self.next), 1));
                return false;
            }
        };
        try t.expectEqual(1, linux.write(fds[1], "\x01", 1));
        try done(owner.view().receive(.{}).then(Echo, .{ .fd = fds[1] }).repeatUntil());
        try t.expectEqual(@as(usize, 0), ctx.fixed_files.available);
        try t.expectEqual(0, pool.borrowed_slots);
        try done(owner.close());
        try t.expectEqual(@as(usize, 1), ctx.fixed_files.available);
    }
}

test "unconnected datagrams distinguish truncation from an empty message" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const pc = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .transport = .datagram, .security = .plaintext }, net.framing.datagram(.{}));
    var a: @TypeOf(pc).Listener(*ex.IoUring) = .{};
    var b: @TypeOf(pc).Listener(*ex.IoUring) = .{};
    try done(pc.listenInto(context, &a, .{}));
    defer done(a.close()) catch unreachable;
    try done(pc.listenInto(context, &b, .{}));
    defer done(b.close()) catch unreachable;
    try done(a.view().send("long", .{ .peer = try b.localEndpoint() }));
    try done(a.view().send("", .{ .peer = try b.localEndpoint() }));
    var buffer: [2]u8 = undefined;
    const first = (try b.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try t.expect(first.context.truncated);
    try t.expectEqualStrings("lo", first.payload);
    const peer = first.context.peer.?;
    const second = (try b.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try t.expect(!second.context.truncated);
    try t.expectEqualStrings("", second.payload);
    try done(b.view().send("ok", .{ .peer = peer }));
    const reply = (try a.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("ok", reply.payload);

    try done(a.view().send("", .{ .peer = try b.localEndpoint() }));
    const datagram = (try b.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try done(b.view().send(datagram.payload, datagram.context));
    const echoed = (try a.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("", echoed.payload);
}

test "receive consumes one datagram per start, including an empty datagram" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.datagram(.{ .max_message_bytes = 8 });
    const Owner = @TypeOf(net.preconnection(.{ .transport = .datagram }, format)).Connection(*ex.IoUring);
    var owner: Owner = .{};
    try owner.adopt(context, fds[0], format, t.allocator);
    defer done(owner.close()) catch unreachable;
    for ([_][]const u8{ "", "next", "end" }) |packet|
        try t.expectEqual(packet.len, linux.write(fds[1], packet.ptr, packet.len));

    const Check = struct {
        expected: []const u8,
        pub fn call(self: @This(), input: Owner.OwnedReceive) !void {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            try t.expectEqualStrings(self.expected, item.message.payload);
        }
    };
    const view = owner.view();
    try done(view.receive(.{}).then(Check, .{""}));
    try done(view.receive(.{}).then(Check, .{"next"}));
    var buf: [8]u8 = undefined;
    const packet = (try view.receiveInto(&buf, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("end", packet.payload);
}

test "partial frames retain the message id across receive calls" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var fds: [2]i32 = undefined;
    const linux = std.os.linux;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    const framer = net.framing.lengthPrefixed(.{ .max_message_bytes = 4 });
    const Owner = @TypeOf(net.preconnection(.{}, framer)).Connection(*ex.IoUring);
    var a: Owner = .{};
    var b: Owner = .{};
    try a.adopt(context, fds[0], framer, t.allocator);
    try b.adopt(context, fds[1], framer, t.allocator);
    defer done(a.close()) catch unreachable;
    defer done(b.close()) catch unreachable;
    try done(a.view().send("ab", .{ .message_id = 4, .total_bytes = 4, .end_of_message = false }));
    try t.expectError(error.ResourceBusy, done(a.view().send("z", .{})));
    var bytes: [4]u8 = undefined;
    const frag1 = (try b.view().receiveInto(&bytes, .{ .partial = true }).syncWait(.{})).?[0].fragment;
    try t.expectEqualStrings("ab", frag1.payload);
    try t.expect(!frag1.context.end_of_message);
    const id = frag1.context.message_id.?;
    try done(a.view().send("cd", .{ .message_id = 4 }));
    const frag2 = (try b.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0].fragment;
    try t.expectEqualStrings("cd", frag2.payload);
    try t.expectEqual(id, frag2.context.message_id.?);
    try t.expect(frag2.context.end_of_message);
    try t.expectError(error.MessageTooBig, done(a.view().send("12345", .{})));
    try done(a.view().send("next", .{}));
    const next_msg = (try b.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0].message;
    try t.expectEqualStrings("next", next_msg.payload);
}

test "early completion preserves the suffix across all receive modes" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const framer = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 64 });
    const Owner = @TypeOf(net.preconnection(.{}, framer)).Connection(*ex.IoUring);
    const Pool = ex.IoUring.ProvidedBufferPool;
    const TakeOne = struct {
        pub fn call(_: @This(), input: Owner.OwnedReceive) !bool {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            try t.expectEqualStrings("ab", item.message.payload);
            return true;
        }
    };
    for ([_]?bool{ null, false, true }) |multi| {
        var fds: [2]i32 = undefined;
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
        defer _ = linux.close(fds[1]);
        var owner: Owner = .{};
        try owner.adopt(context, fds[0], framer, t.allocator);
        var pool: ?Pool = if (multi) |enabled| try Pool.init(t.allocator, context, 11, 1, enabled) else null;
        defer if (pool) |*value| value.deinit();
        defer done(owner.close()) catch unreachable;
        if (pool) |*value| owner.setReceivePool(value);
        const wire = "\x02ab\x00\x03xyz";
        try t.expectEqual(wire.len, linux.write(fds[1], wire, wire.len));
        _ = linux.shutdown(fds[1], linux.SHUT.WR);
        try done(owner.view().receive(.{}).then(TakeOne, .{}).repeatUntil());
        var bytes: [8]u8 = undefined;
        const empty_msg = (try owner.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0].message;
        try t.expectEqualStrings("", empty_msg.payload);
        const tail_msg = (try owner.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0].message;
        try t.expectEqualStrings("xyz", tail_msg.payload);
        try t.expectEqual(Owner.Received.eof, (try owner.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0]);
    }
}

test "a downstream failure or stop cannot replay an already received frame" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var pool = try ex.IoUring.ProvidedBufferPool.init(t.allocator, context, 11, 1, false);
    defer pool.deinit();

    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const framer = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 64 });
    const Owner = @TypeOf(net.preconnection(.{}, framer)).Connection(*ex.IoUring);
    var owner: Owner = .{};
    try owner.adopt(context, fds[0], framer, t.allocator);
    defer done(owner.close()) catch unreachable;
    owner.setReceivePool(&pool);
    const view = owner.view();

    const Reject = struct {
        pub fn call(_: @This(), input: Owner.OwnedReceive) !ex.Just(.{}) {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            try t.expectEqualStrings("ab", item.message.payload);
            return error.Rejected;
        }
    };
    const wire = "\x02ab\x03xyz\x04tail";
    try t.expectEqual(wire.len, linux.write(fds[1], wire, wire.len));
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(fds[1], linux.SHUT.WR)));
    try t.expectError(error.Rejected, done(view.receive(.{}).letValue(Reject, .{})));
    try t.expectEqual(0, pool.borrowed_slots);
    const Stop = struct {
        pub fn call(_: @This(), input: Owner.OwnedReceive) !ex.JustStopped(.{}) {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            try t.expectEqualStrings("xyz", item.message.payload);
            return ex.justStopped(ex.Values(.{}));
        }
    };
    try t.expect((try view.receive(.{}).letValue(Stop, .{}).syncWait(.{})) == null);
    try t.expectEqual(0, pool.borrowed_slots);

    var bytes: [8]u8 = undefined;
    const result = (try view.receiveInto(&bytes, .{}).syncWait(.{})).?[0];
    try t.expectEqualStrings("tail", result.message.payload);
    try t.expectEqual(Owner.Received.eof, (try view.receiveInto(&bytes, .{}).syncWait(.{})).?[0]);
}

test "byte-stream reader and writer share connection state with io.copy" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const linux = std.os.linux;
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.byteStream(.{});
    const Owner = @TypeOf(net.preconnection(.{}, format)).Connection(*ex.IoUring);
    var connection: Owner = .{};
    try connection.adopt(context, fds[0], format, t.allocator);
    defer done(connection.close()) catch unreachable;
    try t.expectEqual(6, linux.write(fds[1], "abcdef", 6));
    _ = linux.shutdown(fds[1], linux.SHUT.WR);
    const view = connection.view();
    var scratch: [2]u8 = undefined;
    try t.expectEqual(4, (try ex.io.copy(view.reader(), view.writer(), &scratch, .{ .max_bytes = 4 }).syncWait(.{})).?[0]);
    const tail = (try view.receiveInto(&scratch, .{}).syncWait(.{})).?[0].fragment;
    try t.expectEqualStrings("ef", tail.payload);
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
    var sockets: [3]P.Listener(*ex.IoUring) = @splat(.{});
    var opened: usize = 0;
    defer for (sockets[0..opened]) |*socket| done(socket.close()) catch unreachable;
    for (&sockets, 0..) |*bound, i| {
        var name: [64]u8 = undefined;
        const endpoint = try Endpoint.unixAbstract(try std.fmt.bufPrint(&name, "zigexec-udp-{d}\x00{d}", .{ linux.getpid(), i }));
        const pc = net.preconnection(.{ .local = endpoint, .transport = .datagram, .security = .plaintext }, format);
        try done(pc.listenInto(context, bound, .{}));
        opened += 1;
        try t.expectEqualDeep(endpoint.address, try bound.localEndpoint());
    }
    const sink = sockets[0].view();
    var buffer: [2]u8 = undefined;
    for (sockets[1..]) |*sender| {
        try done(sender.view().send("hi", .{ .peer = try sink.localEndpoint() }));
    }
    for (0..2) |_| {
        const msg = (try sink.receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
        try t.expectEqualStrings("hi", msg.payload);
        try done(sink.send("ok", .{ .peer = msg.context.peer.? }));
    }
    for (sockets[1..]) |*sender| {
        const msg = (try sender.view().receiveInto(&buffer, .{}).syncWait(.{})).?[0].message;
        try t.expectEqualStrings("ok", msg.payload);
    }
}

test "unsupported security and transport constraints fail without reserving outputs" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const remote = Endpoint.ip4(.{ 127, 0, 0, 1 }, 1);
    const datagram = net.preconnection(.{ .remote = remote, .transport = .datagram }, net.framing.datagram(.{}));
    var udp: @TypeOf(datagram).Connection(*ex.IoUring) = .{};
    try t.expectError(error.UnsupportedSecurityTransport, done(datagram.initiateInto(context, &udp, .{})));
    try t.expectError(error.ResourceClosed, done(udp.close()));
    const contradictory = net.preconnection(.{ .remote = remote, .security = .plaintext, .reliable = .prohibit }, net.framing.byteStream(.{}));
    var stream: @TypeOf(contradictory).Connection(*ex.IoUring) = .{};
    try t.expectError(error.ConflictingTransportRequirements, done(contradictory.initiateInto(context, &stream, .{})));
    if (!net.tls_available) {
        const secure = net.preconnection(.{ .remote = remote }, net.framing.byteStream(.{}));
        try t.expectError(error.TlsUnavailable, done(secure.initiateInto(context, &stream, .{})));
    }
    try t.expectError(error.ResourceClosed, done(stream.close()));
}

test "complete selected frames need no connection allocations" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const linux = std.os.linux;
    const Pool = ex.IoUring.ProvidedBufferPool;
    var pool = try Pool.init(t.allocator, context, 17, 1, false);
    defer pool.deinit();
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 16 });
    const Owner = @TypeOf(net.preconnection(.{}, format)).Connection(*ex.IoUring);
    var connection: Owner = .{};
    var allocations = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try connection.adopt(context, fds[0], format, allocations.allocator());
    defer done(connection.close()) catch unreachable;
    connection.setReceivePool(&pool);
    const wire = "\x02ab\x00\x02cd";
    try t.expectEqual(wire.len, linux.write(fds[1], wire, wire.len));
    _ = linux.shutdown(fds[1], linux.SHUT.WR);
    const Record = struct {
        count: usize = 0,
        result: *usize,
        pub fn call(self: *@This(), input: Owner.OwnedReceive) !bool {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            if (item == .eof) return true;
            const expected = [_][]const u8{ "ab", "", "cd" };
            try t.expectEqualStrings(expected[self.count], item.message.payload);
            self.count += 1;
            self.result.* = self.count;
            return false;
        }
    };
    var count: usize = 0;
    try done(connection.view().receive(.{}).then(Record, .{ .result = &count }).repeatUntil());
    try t.expectEqual(3, count);
    try t.expectEqual(0, allocations.allocations);
    try t.expectEqual(0, pool.borrowed_slots);
    try t.expectEqual(1, pool.peak_borrowed_slots);
}

test "receive reports a suffix preservation failure to the next reader" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var pool = try ex.IoUring.ProvidedBufferPool.init(t.allocator, context, 13, 1, false);
    defer pool.deinit();
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer _ = linux.close(fds[1]);
    const format = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 16 });
    const Owner = @TypeOf(net.preconnection(.{}, format)).Connection(*ex.IoUring);
    var owner: Owner = .{};
    var allocations = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try owner.adopt(context, fds[0], format, allocations.allocator());
    defer done(owner.close()) catch unreachable;
    owner.setReceivePool(&pool);
    const Inspect = struct {
        pub fn call(_: @This(), input: Owner.OwnedReceive) !void {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            try t.expectEqualStrings("ab", item.message.payload);
        }
    };
    const wire = "\x02ab\x02cd";
    try t.expectEqual(wire.len, linux.write(fds[1], wire, wire.len));
    _ = linux.shutdown(fds[1], linux.SHUT.WR);
    try done(owner.view().receive(.{}).then(Inspect, .{}));
    try t.expectEqual(0, pool.borrowed_slots);
    var buf: [8]u8 = undefined;
    try t.expectError(error.OutOfMemory, owner.view().receiveInto(&buf, .{}).syncWait(.{}));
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
    const Owner = @TypeOf(net.preconnection(.{}, Framer{})).Connection(*ex.IoUring);
    var client: Owner = .{};
    var server: Owner = .{};
    try client.adopt(context, fds[0], Framer{}, t.allocator);
    try server.adopt(context, fds[1], Framer{}, t.allocator);
    defer done(client.close()) catch unreachable;
    defer done(server.close()) catch unreachable;
    try done(client.view().send(.{ .tag = 7, .payload = "ok".* }, .{}));
    var storage: [2]u8 = undefined;
    const received = (try server.view().receiveInto(&storage, .{}).syncWait(.{})).?[0].message;
    try t.expectEqual(7, received.metadata);
    try t.expectEqualStrings("ok", received.payload);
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

test "whenAny races resource-owning initiates and missing allocator fails explicitly" {
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const format = net.framing.lengthPrefixed(.{ .max_message_bytes = 64 });
    const listening = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    const P = @TypeOf(listening);
    const ListenerView = P.ListenerView(*ex.IoUring);
    const ConnView = P.ConnectionView(*ex.IoUring);
    const Handle = ex.protocol.sender.ValueOf(P.Initiate(*ex.IoUring));

    // Missing allocator fails explicitly for initiate and resolve.
    const Probe = struct {
        pub fn call(_: @This(), _: anytype) void {}
    };
    try t.expectError(error.MissingAllocator, listening.resolve(context, .{}).then(Probe, .{}).syncWait(.{}));

    const SendPing = struct {
        handle: Handle = undefined,
        const Work = ConnView.Send.LetValue(ConnView.ShutdownWrite, .{});
        pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            const conn = self.handle.view();
            const work = conn.send("win", .{}).letValue(conn.shutdownWrite(), .{});
            return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
        }
    };
    const RecvPing = struct {
        buf: *[8]u8,
        handle: Handle = undefined,
        const Work = ConnView.ReceiveInto.Then(Check, .{});
        pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            const conn = self.handle.view();
            const work = conn.receiveInto(self.buf, .{}).then(Check, .{});
            return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
        }
        const Check = struct {
            pub fn call(_: @This(), ev: ConnView.Received) !void {
                try t.expectEqualStrings("win", ev.message.payload);
            }
        };
    };
    const Race = struct {
        context: *ex.IoUring,
        format: @TypeOf(format),
        buf: *[8]u8,
        handle: Listener = undefined,
        const DelayedInitiate = ex.time.SleepFor(*ex.IoUring).LetValue(P.Initiate(*ex.IoUring), .{});
        const Branches = struct { fast: P.Initiate(*ex.IoUring), slow: DelayedInitiate };
        const Listener = ex.protocol.sender.ValueOf(P.Listen(*ex.IoUring));
        const Work = ex.WhenAll(.{
            ex.WhenAny(Branches).LetValue(SendPing, .{}),
            ListenerView.Accept.LetValue(RecvPing, .{}),
        });
        pub fn call(self: *@This(), handle: Listener) !cleanup.OnDeinit(Listener.closeAsync).LetValue(Work, .{}) {
            self.handle = handle;
            errdefer self.handle.deinit();
            const listener = self.handle.view();
            const addr = try listener.localEndpoint();
            const good = net.preconnection(.{ .remote = .{ .address = addr }, .security = .plaintext }, self.format);
            // Race two initiates; WhenAny keeps the winner open for SendPing and cancels/cleans up the loser.
            const work = ex.whenAll(.{
                ex.whenAny(Branches{
                    .fast = good.initiate(self.context, .{}),
                    .slow = ex.time.sleepFor(self.context, std.time.ns_per_s).letValue(good.initiate(self.context, .{}), .{}),
                }).letValue(SendPing, .{}),
                listener.accept().letValue(RecvPing, .{ .buf = self.buf }),
            });
            return cleanup.onDeinit(&self.handle, Listener.closeAsync).letValue(work, .{});
        }
    };
    var buf: [8]u8 = undefined;
    try done(listening.listen(context, .{}).letValue(Race, .{ .context = context, .format = format, .buf = &buf }).retire());
}

test "acceptPending transfers an independent socket that can be closed or opened after listener cleanup" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const format = net.framing.lengthPrefixed(.{ .max_message_bytes = 64 });
    const listening = net.preconnection(.{ .local = Endpoint.ip4(.{ 127, 0, 0, 1 }, 0), .security = .plaintext }, format);
    const P = @TypeOf(listening);
    const ListenerView = P.ListenerView(*ex.IoUring);
    const ConnView = P.ConnectionView(*ex.IoUring);
    const Handle = ex.protocol.sender.ValueOf(P.Initiate(*ex.IoUring));

    // 1. Consumer closes the pending socket (peer observes EOF).
    {
        var listener: P.Listener(*ex.IoUring) = .{};
        try done(listening.listenInto(context, &listener, .{}));
        defer done(listener.close()) catch unreachable;
        const addr = try listener.localEndpoint();
        const dial = net.preconnection(.{ .remote = .{ .address = addr }, .security = .plaintext }, format);
        var client: P.Connection(*ex.IoUring) = .{};
        try done(dial.initiateInto(context, &client, .{}));
        defer done(client.close()) catch unreachable;

        const Ignore = struct {
            pub fn call(_: @This(), value: ListenerView.Pending) void {
                var pending = value;
                pending.deinit();
            }
        };
        try done(listener.view().acceptPending().then(Ignore, .{}));
        var buf: [8]u8 = undefined;
        try t.expectEqual(ConnView.Received.eof, (try client.view().receiveInto(&buf, .{}).syncWait(.{})).?[0]);
    }

    // 2. A moved pending socket outlives the listener.
    {
        var listener: P.Listener(*ex.IoUring) = .{};
        try done(listening.listenInto(context, &listener, .{}));
        const addr = try listener.localEndpoint();
        const dial = net.preconnection(.{ .remote = .{ .address = addr }, .security = .plaintext }, format);
        var client: P.Connection(*ex.IoUring) = .{};
        try done(dial.initiateInto(context, &client, .{}));
        defer done(client.close()) catch unreachable;

        var received = (try listener.view().acceptPending().syncWait(.{ .allocator = t.allocator })).?[0];
        var pending = received.move();
        try t.expectEqual(-1, received.fd);
        errdefer pending.deinit();

        // Close the listener BEFORE opening the pending connection!
        try done(listener.close());

        try done(client.view().send("after-close", .{}));
        try done(client.view().shutdownWrite());

        const ReadOne = struct {
            buf: *[16]u8,
            handle: Handle = undefined,
            const Work = ConnView.ReceiveInto.Then(Check, .{});
            pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
                self.handle = handle;
                const conn = self.handle.view();
                const work = conn.receiveInto(self.buf, .{}).then(Check, .{});
                return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
            }
            const Check = struct {
                pub fn call(_: @This(), ev: ConnView.Received) !void {
                    try t.expectEqualStrings("after-close", ev.message.payload);
                }
            };
        };
        var buf: [16]u8 = undefined;
        try done(pending.move().open().letValue(ReadOne, .{ .buf = &buf }).retire());
    }

    // 3. pending.deinit() closes the fd cleanly when spawn fails before open() starts.
    {
        var listener: P.Listener(*ex.IoUring) = .{};
        try done(listening.listenInto(context, &listener, .{}));
        defer done(listener.close()) catch unreachable;
        const addr = try listener.localEndpoint();
        const dial = net.preconnection(.{ .remote = .{ .address = addr }, .security = .plaintext }, format);
        var client: P.Connection(*ex.IoUring) = .{};
        try done(dial.initiateInto(context, &client, .{}));
        defer done(client.close()) catch unreachable;

        var pending = (try listener.view().acceptPending().syncWait(.{ .allocator = t.allocator })).?[0];
        const raw_fd = pending.fd;
        pending.deinit();
        try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(raw_fd, linux.F.GETFD, 0)));
    }
}

test "framed server spawns independent queries and serializes replies on the same connection" {
    const linux = std.os.linux;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    const pool = try ex.ThreadPool.init(t.allocator, 2);
    defer pool.deinit();
    var fds: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    const format = net.framing.lengthPrefixed(.{ .prefix = .u8_be, .max_message_bytes = 16 });
    const Owner = @TypeOf(net.preconnection(.{}, format)).Connection(*ex.IoUring);
    var client: Owner = .{};
    var server: Owner = .{};
    try client.adopt(context, fds[0], format, t.allocator);
    defer done(client.close()) catch unreachable;
    try server.adopt(context, fds[1], format, t.allocator);
    defer done(server.close()) catch unreachable;
    for ([_][]const u8{ "0", "1", "2" }) |id| try done(client.view().send(id, .{}));
    try done(client.view().shutdownWrite());

    const Handler = struct {
        scope: *ex.CountingScope,
        workers: *ex.ThreadPool,
        ids: *[3]u8,
        count: usize = 0,
        fn failed(err: anyerror) void {
            std.debug.panic("query failed {s}", .{@errorName(err)});
        }
        fn query(output: *u8, id: u8) void {
            output.* = "abc"[id];
        }
        pub fn call(self: *@This(), input: Owner.OwnedReceive) !bool {
            var owner_item = input;
            defer owner_item.deinit();
            const item = owner_item.event;
            if (item == .eof) return true;
            const id = try std.fmt.parseInt(u8, item.message.payload, 10);
            const job = ex.just(.{}).then(query, .{ &self.ids[self.count], id }).startsOn(self.workers.getScheduler()).uponError(failed, .{});
            try ex.spawn(job, self.scope.getToken(), .{ .allocator = t.allocator });
            self.count += 1;
            return false;
        }
    };
    var ids: [3]u8 = undefined;
    const conn = server.view();
    var scope: ex.CountingScope = .{};
    defer scope.deinit();
    const result = conn.receive(.{}).then(Handler, .{ .scope = &scope, .workers = pool, .ids = &ids }).repeatUntil().syncWait(.{});
    scope.close();
    try done(scope.join());
    _ = try result;
    for (&ids) |*id| try done(conn.send(@as(*[1]u8, @ptrCast(id)), .{}));
    try done(conn.shutdownWrite());

    var bytes: [16]u8 = undefined;
    var seen: [3]bool = @splat(false);
    for (0..3) |_| {
        const reply = (try client.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0].message;
        try t.expectEqual(1, reply.payload.len);
        const i = reply.payload[0] - 'a';
        try t.expect(i < seen.len and !seen[i]);
        seen[i] = true;
    }
    try t.expectEqual(Owner.Received.eof, (try client.view().receiveInto(&bytes, .{}).syncWait(.{})).?[0]);
}
