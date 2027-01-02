//! Single-owner io_uring echo. Keep one operation per connection in flight,
//! hold the received allocation through short writes, and drain on scope stop.
const std = @import("std");
const xev = @import("xev").IO_Uring;
const linux = std.os.linux;
const allocator = std.heap.c_allocator;

const Options = struct {
    port: u16 = 0,
    entries: u16 = 64,
    max_connections: usize = 256,
    sessions: ?usize = null,
    cancel_on_last: bool = false,
    nodelay: bool = false,

    fn parse(argv: std.process.Args) !Options {
        var args = std.process.Args.Iterator.init(argv);
        _ = args.next();
        var opts = Options{ .port = try std.fmt.parseInt(u16, args.next() orelse "0", 10) };
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--tcp-nodelay")) {
                opts.nodelay = true;
            } else if (std.mem.eql(u8, arg, "--cancel-on-last")) {
                opts.cancel_on_last = true;
            } else if (std.mem.eql(u8, arg, "--no-defer-taskrun")) {
                // libxev's io_uring backend already creates the ring with flags = 0.
            } else if (std.mem.eql(u8, arg, "--entries")) {
                opts.entries = try std.fmt.parseInt(u16, args.next() orelse return error.InvalidArgument, 10);
            } else if (std.mem.eql(u8, arg, "--max-connections")) {
                opts.max_connections = try std.fmt.parseInt(usize, args.next() orelse return error.InvalidArgument, 10);
            } else if (std.mem.eql(u8, arg, "--sessions")) {
                opts.sessions = try std.fmt.parseInt(usize, args.next() orelse return error.InvalidArgument, 10);
            } else return error.InvalidArgument;
        }
        if (opts.max_connections == 0 or opts.sessions == 0 or (opts.cancel_on_last and opts.sessions == null))
            return error.InvalidArgument;
        return opts;
    }
};

const Server = struct {
    options: Options,
    socket: xev.TCP,
    accept_op: xev.Completion = .{},
    clients: std.DoublyLinkedList = .{},
    active: usize = 0,
    stopping: bool = false,
    failure: ?anyerror = null,

    fn accept(self: *Server, loop: *xev.Loop) void {
        if (self.stopping or self.options.sessions == 0 or self.active == self.options.max_connections) return;
        if (self.accept_op.state() == .dead) self.socket.accept(loop, &self.accept_op, Server, self, accepted);
    }

    // Called from the accept callback with admission already disarmed.
    fn stop(self: *Server, loop: *xev.Loop, failure: ?anyerror) void {
        self.stopping = true;
        self.failure = failure;
        var cursor = self.clients.first;
        while (cursor) |link| : (cursor = link.next) {
            const client: *Client = @fieldParentPtr("link", link);
            if (client.closing) continue;
            client.cancel_pending = true;
            loop.cancel(&client.io, &client.cancel_op, Client, client, Client.canceled);
        }
    }

    fn accepted(ud: ?*Server, loop: *xev.Loop, _: *xev.Completion, result: xev.AcceptError!xev.TCP) xev.CallbackAction {
        const self = ud.?;
        const socket = result catch |err| {
            if (err == error.Again) {
                std.debug.print("accept error: {s}\n", .{@errorName(err)});
                return .rearm;
            }
            self.stop(loop, err);
            return .disarm;
        };
        const client = allocator.create(Client) catch |err| {
            _ = linux.close(socket.fd);
            self.stop(loop, err);
            return .disarm;
        };
        client.* = .{ .server = self, .socket = socket };
        self.clients.prepend(&client.link);
        self.active += 1;
        client.receive(loop);
        if (self.options.sessions) |*remaining| {
            remaining.* -= 1;
            if (remaining.* == 0 and self.options.cancel_on_last) self.stop(loop, null);
        }
        self.accept(loop);
        return .disarm;
    }
};

const Client = struct {
    server: *Server,
    socket: xev.TCP,
    link: std.DoublyLinkedList.Node = .{},
    io: xev.Completion = .{},
    cancel_op: xev.Completion = .{},
    cancel_pending: bool = false,
    closing: bool = false,
    buffer: ?[]u8 = null,

    fn receive(self: *Client, loop: *xev.Loop) void {
        // Match the owned byte-stream receive in async_echo, including its
        // allocation lifetime. No new receive until the full send completes.
        const bytes = allocator.alloc(u8, 16 * 1024) catch |err| return self.close(loop, err);
        self.buffer = bytes;
        self.socket.read(loop, &self.io, .{ .slice = bytes }, Client, self, read);
    }

    fn read(ud: ?*Client, loop: *xev.Loop, _: *xev.Completion, socket: xev.TCP, _: xev.ReadBuffer, result: xev.ReadError!usize) xev.CallbackAction {
        const self = ud.?;
        if (self.server.stopping) {
            self.close(loop, null);
            return .disarm;
        }
        const n = result catch |err| switch (err) {
            error.EOF => 0,
            else => {
                self.close(loop, err);
                return .disarm;
            },
        };
        if (n == 0) {
            socket.shutdown(loop, &self.io, Client, self, shutdown);
        } else {
            socket.write(loop, &self.io, .{ .slice = self.buffer.?[0..n] }, Client, self, written);
        }
        return .disarm;
    }

    fn written(ud: ?*Client, loop: *xev.Loop, _: *xev.Completion, socket: xev.TCP, buffer: xev.WriteBuffer, result: xev.WriteError!usize) xev.CallbackAction {
        const self = ud.?;
        if (self.server.stopping) {
            self.close(loop, null);
            return .disarm;
        }
        const n = result catch |err| {
            self.close(loop, err);
            return .disarm;
        };
        if (n == 0) {
            self.close(loop, error.WriteZero);
        } else if (n < buffer.slice.len) {
            socket.write(loop, &self.io, .{ .slice = buffer.slice[n..] }, Client, self, written);
        } else {
            self.releaseBuffer();
            self.receive(loop);
        }
        return .disarm;
    }

    fn shutdown(ud: ?*Client, loop: *xev.Loop, _: *xev.Completion, _: xev.TCP, result: xev.ShutdownError!void) xev.CallbackAction {
        const self = ud.?;
        if (result) |_| self.close(loop, null) else |err| self.close(loop, if (self.server.stopping) null else err);
        return .disarm;
    }

    fn releaseBuffer(self: *Client) void {
        if (self.buffer) |bytes| allocator.free(bytes);
        self.buffer = null;
    }

    // The original CQE and the cancellation CQE may arrive in either order.
    // Never recycle the completion address or release admission ahead of both.
    fn close(self: *Client, loop: *xev.Loop, failure: ?anyerror) void {
        if (failure) |err| std.debug.print("session error: {s}\n", .{@errorName(err)});
        self.releaseBuffer();
        self.closing = true;
        if (!self.cancel_pending) self.socket.close(loop, &self.io, Client, self, closed);
    }

    fn canceled(ud: ?*Client, loop: *xev.Loop, _: *xev.Completion, result: xev.CancelError!void) xev.CallbackAction {
        const self = ud.?;
        self.cancel_pending = false;
        result catch |err| {
            if (err != error.NotFound and err != error.ExpirationInProgress) self.server.failure = err;
            // A queued request can miss its cancel. Wake any outstanding I/O.
            if (!self.closing) _ = linux.shutdown(self.socket.fd, linux.SHUT.RDWR);
        };
        if (self.closing) self.socket.close(loop, &self.io, Client, self, closed);
        return .disarm;
    }

    fn closed(ud: ?*Client, loop: *xev.Loop, _: *xev.Completion, _: xev.TCP, result: xev.CloseError!void) xev.CallbackAction {
        const self = ud.?;
        const server = self.server;
        result catch |err| std.debug.print("session error: {s}\n", .{@errorName(err)});
        server.clients.remove(&self.link);
        server.active -= 1;
        allocator.destroy(self);
        server.accept(loop);
        return .disarm;
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const options = try Options.parse(init.args);
    // libxev sends without MSG_NOSIGNAL. Report a broken pipe through written.
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = @splat(0), .flags = 0 }, null);
    var loop = try xev.Loop.init(.{ .entries = options.entries });
    defer loop.deinit();
    const endpoint = try std.Io.net.IpAddress.parse("127.0.0.1", options.port);
    const socket = try xev.TCP.init(endpoint);
    defer _ = linux.close(socket.fd);
    try socket.bind(endpoint);
    if (options.nodelay) {
        const one: c_int = 1;
        if (linux.errno(linux.setsockopt(socket.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one), @sizeOf(c_int))) != .SUCCESS)
            return error.SetNoDelay;
    }
    try socket.listen(512);
    var addr: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(@TypeOf(addr));
    if (linux.errno(linux.getsockname(socket.fd, @ptrCast(&addr), &len)) != .SUCCESS) return error.GetSockName;
    var server = Server{ .options = options, .socket = socket };
    server.accept(&loop);
    std.debug.print("listening on 127.0.0.1:{d}\n", .{std.mem.bigToNative(u16, addr.port)});
    try loop.run(.until_done);
    if (server.failure) |err| return err;
    if (server.active != 0 or server.clients.first != null or server.options.sessions != 0) return error.IncompleteDrain;
}
