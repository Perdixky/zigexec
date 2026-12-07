//! TCP echo using the scoped listener and bounded service API.
const std = @import("std");
const ex = @import("zigexec");
const Context = *ex.IoUring;
const Stream = ex.net.TcpStreamView(Context);

const Echo = struct {
    const Handler = struct {
        stream: Stream,
        pub fn call(self: @This(), bytes: []const u8) Stream.SendAll {
            return self.stream.sendAll(bytes);
        }
    };

    const Writes = Stream.Chunks.TransformEach(ex.Upstream.LetValue(Handler));

    pub fn call(_: @This(), stream: Stream) Writes.IgnoreAllValues {
        const write = ex.upstream().letValue(Handler, .{stream});
        return stream.chunks(.{}).transformEach(write).ignoreAllValues();
    }
};

const Listen = struct {
    multishot: bool,
    tcp_nodelay: bool,

    const Service = ex.net.ServeOn(Context, Echo);
    pub fn call(self: @This(), listener: ex.net.ListenerView(Context)) !Service {
        const address = try listener.localEndpoint();
        std.debug.print("listening on 127.0.0.1:{d}\n", .{address.ipv4.port});
        return ex.net.serveOn(listener, .{
            .max_connections = 256,
            .tcp_nodelay = self.tcp_nodelay,
            .provided_buffers = if (self.multishot) .{ .group = 1, .count = 512 } else null,
        }, Echo{});
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const port = try std.fmt.parseInt(u16, args.next() orelse "9000", 10);
    var multishot = false;
    var tcp_nodelay = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--multishot")) {
            multishot = true;
        } else if (std.mem.eql(u8, arg, "--tcp-nodelay")) {
            tcp_nodelay = true;
        } else return error.InvalidArgument;
    }
    const allocator = std.heap.page_allocator;
    const context = try ex.IoUring.init(allocator, .{ .entries = 64 });
    defer context.deinit();
    const endpoint = try ex.net.Endpoint.parse("127.0.0.1", port);
    _ = try ex.net.withListener(context, endpoint, .{ .backlog = 64 }, Listen{ .multishot = multishot, .tcp_nodelay = tcp_nodelay })
        .syncWait(.{ .allocator = allocator });
}
