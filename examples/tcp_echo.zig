//! Linux TCP echo server using zigexec + io_uring, without std.Io or libc.
//! Run: zig build run-echo -- [port] [--once]
//! One reactor owns the accept operation and an intrusive list of client operations.
const std = @import("std");
const ex = @import("zigexec");
const linux = std.os.linux;
const provided = @import("provided_echo.zig");
const Io = ex.io.For(*ex.IoUring);

// Each Client owns this buffer at a stable address until its completion.
// No buffer points into the accept operation or a temporary sender.
const BasicEcho = struct {
    context: *ex.IoUring,
    socket: i32,
    buffer: [16 * 1024]u8 = undefined,

    const Loop = Io.Recv.LetValue(EchoChunk).Then(DiscardCount).Repeat().UponError(PeerError);
    pub fn call(self: *@This()) Loop {
        return Io.recv(self.context, self.socket, &self.buffer, 0)
            .letValue(EchoChunk, .{self})
            .then(DiscardCount, .{})
            .repeat()
            .uponError(PeerError, .{});
    }
};
const EchoChunk = struct {
    connection: *BasicEcho,
    pub fn call(self: @This(), received: usize) error{EndOfStream}!Io.SendAll {
        if (received == 0) return error.EndOfStream;
        const c = self.connection;
        return Io.sendAll(c.context, c.socket, c.buffer[0..received], linux.MSG.NOSIGNAL);
    }
};
const DiscardCount = struct {
    pub fn call(_: @This(), _: usize) void {}
};
const PeerError = struct {
    pub fn call(_: @This(), err: anyerror) void {
        if (err != error.EndOfStream) std.debug.print("connection: {s}\n", .{@errorName(err)});
    }
};
// Both receive modes share one accept loop and reactor-owned client lifetime.
fn Application(comptime selected: bool) type {
    return struct {
        const Echo = if (selected) provided.Echo else BasicEcho;
        const Client = struct {
            server: *Server,
            previous: ?*Client = null,
            next: ?*Client = null,
            operation: ex.Connection(Echo.Loop, *Client) = undefined,
            echo: Echo,

            pub fn getEnv(_: *Client) ex.UnstoppableEnv {
                return .{};
            }
            pub fn setValue(self: *Client, _: *const ex.Values(.{})) void {
                defer self.completeOwnership();
            }
            pub fn setStopped(self: *Client) void {
                defer self.completeOwnership();
            }
            pub fn setError(self: *Client, err: anyerror) void {
                defer self.completeOwnership();
                std.debug.print("connection: {s}\n", .{@errorName(err)});
            }
            fn completeOwnership(self: *Client) void {
                const server = self.server;
                if (self.previous) |previous| previous.next = self.next else server.clients = self.next;
                if (self.next) |next| next.previous = self.previous;
                _ = linux.close(self.echo.socket);
                server.allocator.destroy(self);
                server.finishIfDrained();
            }
        };

        const Dispatch = struct {
            server: *Server,
            pub fn call(self: @This(), socket: i32) !bool {
                const server = self.server;
                errdefer _ = linux.close(socket);
                if (server.tcp_nodelay) {
                    const one: i32 = 1;
                    _ = try checked("TCP_NODELAY", linux.setsockopt(socket, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one).ptr, @sizeOf(i32)));
                }
                const client = try server.allocator.create(Client);
                client.* = .{
                    .server = server,
                    .next = server.clients,
                    .echo = if (selected) .{ .context = server.context, .socket = socket, .pool = &server.pool.? } else .{ .context = server.context, .socket = socket },
                };
                if (server.clients) |head| head.previous = client;
                server.clients = client;
                ex.connectInto(&client.operation, client.echo.call(), client);
                client.operation.start(); // May synchronously retire and destroy client.
                return server.once;
            }
        };

        const Server = struct {
            allocator: std.mem.Allocator,
            context: *ex.IoUring,
            listener: i32,
            pool: ?provided.Pool = null,
            buffer_count: u16 = 512,
            multishot: bool = false,
            show_stats: bool = false,
            tcp_nodelay: bool = false,
            ready_port: ?u16 = null,
            once: bool,
            clients: ?*Client = null,
            accept_finished: bool = false,
            failure: ?anyerror = null,
            done: ex.RunLoop = .{},
            launch_task: ex.ScheduleTask = .{ .run = launch },
            accept_operation: ex.Connection(AcceptLoop, *Server) = undefined,
            const AcceptLoop = Io.Accept.Then(Dispatch).RepeatUntil();

            pub fn getEnv(_: *Server) ex.UnstoppableEnv {
                return .{};
            }
            pub fn setValue(self: *Server, _: *const ex.Values(.{})) void {
                defer self.completeOwnership();
            }
            pub fn setError(self: *Server, err: anyerror) void {
                defer self.completeOwnership();
                self.failure = err;
                // This context belongs exclusively to the server. Shutdown cancels all
                // pending I/O; clients retire through their real kernel completions.
                self.context.shutdown();
            }
            pub fn setStopped(self: *Server) void {
                self.setError(error.ServerStopped);
            }
            fn completeOwnership(self: *Server) void {
                self.accept_finished = true;
                self.finishIfDrained();
            }
            fn finishIfDrained(self: *Server) void {
                if (!self.accept_finished or self.clients != null) return;
                if (self.pool) |*group| {
                    if (self.show_stats) std.debug.print("enobufs={d}\n", .{group.no_buffers});
                    group.deinit();
                    self.pool = null;
                }
                self.done.finish();
            }
            fn launch(task: *ex.ScheduleTask) void {
                const self: *Server = @fieldParentPtr("launch_task", task);
                if (selected) {
                    self.pool = provided.Pool.init(self.allocator, self.context, 1, self.buffer_count, self.multishot) catch |err| return self.setError(err);
                }
                if (self.ready_port) |port| std.debug.print("listening on 127.0.0.1:{d}\n", .{port});
                const sender = Io.accept(self.context, self.listener, linux.SOCK.CLOEXEC)
                    .then(Dispatch, .{self}).repeatUntil();
                ex.connectInto(&self.accept_operation, sender, self);
                self.accept_operation.start();
            }
            fn run(self: *Server) !void {
                // Dispatch even the first start to the reactor: an inline failure or
                // start/complete race must not move list bookkeeping onto main.
                try self.context.getScheduler().submit(&self.launch_task);
                self.done.run(); // The only cross-thread notification is final drain.
                if (self.failure) |err| return err;
            }
        };
    };
}

fn checked(comptime name: []const u8, result: usize) !usize {
    const err = linux.errno(result);
    if (err != .SUCCESS) {
        std.debug.print("{s}: {s}\n", .{ name, @tagName(err) });
        return error.SocketSetupFailed;
    }
    return result;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const port_text = args.next() orelse "9000";
    if (std.mem.eql(u8, port_text, "--help")) {
        std.debug.print("usage: zigexec-tcp-echo [port] [--once] [--multishot|--provided-single] [--entries N] [--buffers N] [--stats] [--tcp-nodelay]\n", .{});
        return;
    }
    const port = try std.fmt.parseInt(u16, port_text, 10);
    var once = false;
    var mode: enum { basic, single, multi } = .basic;
    var entries: u16 = 64;
    var buffers: u16 = 512;
    var stats = false;
    var tcp_nodelay = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--once")) {
            once = true;
        } else if (std.mem.eql(u8, arg, "--multishot")) {
            mode = .multi;
        } else if (std.mem.eql(u8, arg, "--provided-single")) {
            mode = .single;
        } else if (std.mem.eql(u8, arg, "--entries")) {
            entries = try std.fmt.parseInt(u16, args.next() orelse return error.InvalidArgument, 10);
        } else if (std.mem.eql(u8, arg, "--buffers")) {
            buffers = try std.fmt.parseInt(u16, args.next() orelse return error.InvalidArgument, 10);
        } else if (std.mem.eql(u8, arg, "--tcp-nodelay")) {
            tcp_nodelay = true;
        } else if (std.mem.eql(u8, arg, "--stats")) {
            stats = true;
        } else return error.InvalidArgument;
    }
    const allocator = std.heap.page_allocator;
    const context = try ex.IoUring.init(allocator, .{ .entries = entries });
    defer context.deinit();
    const listener: i32 = @intCast(try checked("socket", linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer _ = linux.close(listener);
    const reuse: i32 = 1;
    _ = try checked("setsockopt", linux.setsockopt(listener, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&reuse).ptr, @sizeOf(i32)));
    var address: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
    };
    _ = try checked("bind", linux.bind(listener, @ptrCast(&address), @sizeOf(@TypeOf(address))));
    _ = try checked("listen", linux.listen(listener, 64));
    var address_length: linux.socklen_t = @sizeOf(@TypeOf(address));
    _ = try checked("getsockname", linux.getsockname(listener, @ptrCast(&address), &address_length));
    const ready_port = std.mem.bigToNative(u16, address.port);
    if (mode != .basic) {
        var server: Application(true).Server = .{
            .allocator = allocator,
            .context = context,
            .listener = listener,
            .once = once,
            .multishot = mode == .multi,
            .buffer_count = buffers,
            .show_stats = stats,
            .ready_port = ready_port,
            .tcp_nodelay = tcp_nodelay,
        };
        try server.run();
    } else {
        var server: Application(false).Server = .{ .allocator = allocator, .context = context, .listener = listener, .once = once, .ready_port = ready_port, .tcp_nodelay = tcp_nodelay };
        try server.run();
    }
}

test "manual dispatch closes the accepted descriptor when allocation fails" {
    const t = std.testing;
    const context = try ex.IoUring.init(t.allocator, .{});
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    _ = try checked("socketpair", linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[1]);
    var server: Application(false).Server = .{ .allocator = t.failing_allocator, .context = context, .listener = -1, .once = false };
    try t.expectError(error.OutOfMemory, (Application(false).Dispatch{ .server = &server }).call(sockets[0]));
    try t.expectEqual(linux.E.BADF, linux.errno(linux.close(sockets[0])));
    try t.expect(server.clients == null);
}

test "accept failure cancels and drains manually owned client operations" {
    const t = std.testing;
    const context = try ex.IoUring.init(t.allocator, .{ .entries = 2 });
    defer context.deinit();
    var sockets: [2]i32 = undefined;
    _ = try checked("socketpair", linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets));
    defer _ = linux.close(sockets[1]);
    var server: Application(false).Server = .{ .allocator = t.allocator, .context = context, .listener = -1, .once = false };
    const Setup = struct {
        task: ex.ScheduleTask = .{ .run = run },
        server: *Application(false).Server,
        socket: i32,
        fn run(task: *ex.ScheduleTask) void {
            const self: *@This() = @fieldParentPtr("task", task);
            _ = (Application(false).Dispatch{ .server = self.server }).call(self.socket) catch @panic("fixture allocation failed");
            // The peer remains open and sends nothing, so this client is pending
            // until the invalid listener causes server-wide context shutdown.
            Application(false).Server.launch(&self.server.launch_task);
        }
    };
    var setup: Setup = .{ .server = &server, .socket = sockets[0] };
    try context.getScheduler().submit(&setup.task);
    server.done.run();
    try t.expectEqual(error.BadFileDescriptor, server.failure.?);
    try t.expect(server.accept_finished);
    try t.expect(server.clients == null);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.close(sockets[0])));
}
