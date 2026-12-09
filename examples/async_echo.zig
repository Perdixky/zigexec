//! Echo server using the public preconnection and message sequence API.
const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;
fn Echo(comptime Stream: type) type {
    return struct {
        const Reply = struct {
            stream: Stream,
            pub fn call(self: @This(), frame: Stream.Message) Stream.Send {
                return self.stream.send(frame.payload, .{});
            }
        };
        const Writes = Stream.Messages.TransformEach(ex.Upstream.LetValue(Reply));
        pub fn call(_: @This(), stream: Stream) Writes.IgnoreAllValues {
            return stream.messages(.{}).transformEach(ex.upstream().letValue(Reply, .{stream})).ignoreAllValues();
        }
    };
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    var port: u16 = 9000;
    var entries: u16 = 64;
    var cq_entries: ?u32 = null;
    var buffers: u16 = 512;
    var once = false;
    var mode: enum { basic, single, multi } = .basic;
    var stats = false;
    var tcp_nodelay = false;
    var saw_port = false;
    var framed = false;
    var cert: ?[:0]const u8 = null;
    var key: ?[:0]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--once")) {
            once = true;
        } else if (std.mem.eql(u8, arg, "--multishot")) {
            mode = .multi;
        } else if (std.mem.eql(u8, arg, "--provided-single")) {
            mode = .single;
        } else if (std.mem.eql(u8, arg, "--entries")) {
            entries = try std.fmt.parseInt(u16, args.next() orelse return error.InvalidArgument, 10);
        } else if (std.mem.eql(u8, arg, "--cq-entries")) {
            cq_entries = try std.fmt.parseInt(u32, args.next() orelse return error.InvalidArgument, 10);
        } else if (std.mem.eql(u8, arg, "--buffers")) {
            buffers = try std.fmt.parseInt(u16, args.next() orelse return error.InvalidArgument, 10);
        } else if (std.mem.eql(u8, arg, "--tcp-nodelay")) {
            tcp_nodelay = true;
        } else if (std.mem.eql(u8, arg, "--stats")) {
            stats = true;
        } else if (std.mem.eql(u8, arg, "--length-prefixed")) {
            framed = true;
        } else if (std.mem.eql(u8, arg, "--tls-cert")) {
            cert = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--tls-key")) {
            key = args.next() orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("usage: zigexec-async-echo [port] [--once] [--multishot|--provided-single] [--entries N] [--cq-entries N] [--buffers N] [--stats] [--tcp-nodelay] [--length-prefixed] [--tls-cert FILE --tls-key FILE]\n", .{});
            return;
        } else if (!saw_port) {
            port = try std.fmt.parseInt(u16, arg, 10);
            saw_port = true;
        } else return error.InvalidArgument;
    }
    const allocator = std.heap.page_allocator;
    const context = try ex.IoUring.init(allocator, .{ .entries = entries, .completion_entries = cq_entries });
    defer context.deinit();
    const credentials: net.TlsServer = .{ .certificate = cert orelse "", .private_key = key orelse "" };
    if ((cert == null) != (key == null)) return error.InvalidArgument;
    const security: net.Security = if (cert == null) .plaintext else .{ .tls_server = &credentials };
    const endpoint = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, port);
    var no_buffers: usize = 0;
    const policy: net.ServeOptions = .{
        .max_connections = 256,
        .max_sessions = if (once) 1 else null,
        .provided_buffers = if (mode != .basic) .{ .group = 1, .count = buffers, .multishot = mode == .multi } else null,
        .no_buffers = if (stats) &no_buffers else null,
    };
    if (framed) {
        try run(context, endpoint, security, net.framing.lengthPrefixed(.{ .max_message_bytes = 1024 * 1024 }), policy, tcp_nodelay, allocator);
    } else {
        try run(context, endpoint, security, net.framing.byteStream(.{}), policy, tcp_nodelay, allocator);
    }
    if (stats) std.debug.print("enobufs={d}\n", .{no_buffers});
}

fn run(context: *ex.IoUring, endpoint: net.Endpoint, security: net.Security, format: anytype, policy: net.ServeOptions, nodelay: bool, allocator: std.mem.Allocator) !void {
    const pc = net.preconnection(.{ .local = endpoint, .security = security }, format);
    const P = @TypeOf(pc);
    const env = .{ .allocator = allocator };
    var listener: P.Listener = .{};
    _ = (try pc.listen(context, &listener, .{ .tcp_nodelay = nodelay, .backlog = 512 }).syncWait(env)) orelse return;
    defer _ = listener.close().syncWait(env) catch {};
    const address = try listener.localEndpoint();
    std.debug.print("listening on 127.0.0.1:{d}\n", .{address.ipv4.port});
    _ = try net.serve(listener.view(), policy, Echo(P.Connection.View){}).syncWait(env);
}
