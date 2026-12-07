# TCP, UDP, and Unix sockets

**English** · [简体中文](networking.zh-CN.md) · [Documentation](README.md)

## Serving connections

A handler receives a stream view and returns the sender for one connection. Here, every received slice is echoed back before the next item is acknowledged.

The stream view exposes method results as named types. Use `Stream.SendAll` in a return declaration and `stream.sendAll(bytes)` to construct the sender. `Stream.Chunks` names the sequence returned by `stream.chunks(options)`.

```zig
const std = @import("std");
const ex = @import("zigexec");
const C = *ex.IoUring;
const Stream = ex.net.TcpStreamView(C);

const EchoChunk = struct {
    stream: Stream,
    pub fn call(self: @This(), bytes: []const u8) Stream.SendAll {
        return self.stream.sendAll(bytes);
    }
};

const Echo = struct {
    const Writes = Stream.Chunks.TransformEach(ex.Upstream.LetValue(EchoChunk));

    pub fn call(_: @This(), stream: Stream) Writes.IgnoreAllValues {
        const write = ex.upstream().letValue(EchoChunk, .{stream});
        return stream.chunks(.{}).transformEach(write).ignoreAllValues();
    }
};

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const ctx = try ex.IoUring.init(allocator, .{});
    defer ctx.deinit();
    const endpoint = try ex.net.Endpoint.parse("127.0.0.1", 9000);
    const service: ex.net.Serve(C, Echo) = ex.net.serve(ctx, endpoint, .{ .max_connections = 128 }, Echo{});
    _ = try service.syncWait(.{ .allocator = allocator });
}
```

The [repository example](../examples/async_echo.zig) adds a port argument and an optional multishot buffer pool. It uses `withListener` to print the bound address before starting `serveOn`. You can run it with `zig build run-async-echo -- 9000`.

`max_connections` bounds sessions admitted by the service. Set `.session_errors = .fail_fast` to stop the service on a session error. To stop a running service, supply a stop token and request stop from its owner. The service stops accepting and drains its sessions. A shared context keeps running for other services.

The adaptor receives an item sender. Its completion acknowledges the borrowed slice after cleanup. `ignoreAllValues` returns an ordinary sender for the entire subscription. A sequence error or stopped completion takes precedence. On normal sequence completion the first item error or stop is forwarded. [stdexec transform_each](https://github.com/NVIDIA/stdexec/blob/9c452a021bec0d8ddc66d40088b5d3843e2aa24c/include/exec/sequence/transform_each.hpp) · [stdexec ignore_all_values](https://github.com/NVIDIA/stdexec/blob/9c452a021bec0d8ddc66d40088b5d3843e2aa24c/include/exec/sequence/ignore_all_values.hpp)

## Choose a transfer strategy

| Goal | Entry point | Completion |
|---|---|---|
| Read some bytes | `stream.recv(buffer)` | Number of bytes read, or zero at EOF |
| Read a fixed-length frame | `stream.recvExact(buffer)` | Full byte count, or `UnexpectedEof` |
| Send the entire payload | `stream.sendAll(bytes)` | Full byte count, or an error/stop after a possible partial send |
| Send EOF while continuing to receive | `stream.shutdownWrite()` | Empty success tuple |
| Process an ongoing byte stream | `stream.chunks(options).transformEach(adaptor).ignoreAllValues()` | Completion after EOF, error, or stop and after outstanding acknowledgement |

TCP chunk boundaries follow receive completions. For a length-prefixed protocol, read the header with `recvExact`, validate the length, and read the body separately. A chunk slice is valid until the handler sender completes and cleans up. Copy any bytes you need after that point. A handler may finish on a different scheduler. For provided buffers, the reactor performs the buffer return.

## Endpoints, client connections, and DNS

- `Endpoint.parse("127.0.0.1", port)` and `Endpoint.parse("::1", port)` construct numeric endpoints. Numeric IPv6 scope IDs are accepted. Use `Endpoint.unixPath` or `Endpoint.unixAbstract` for Unix sockets. The application manages a filesystem socket path.
- Use `net.withConnection(ctx, endpoint, options, handler)` for a scoped client session. Use `dial` for explicit ownership or `dialHost` for hostname lookup followed by connection attempts. Each candidate in `dialHost` shares the same deadline.
- `listen` and `listener.accept()` hand off resources through tickets. Take a ticket into a `Listener(C)` or `TcpStream(C)` from a continuation, then borrow its view. The accept ticket exposes the peer as `ticket.metadata`. Use `listener.localEndpoint()` on a listener view to discover the port assigned for port 0. With `listener.connections()`, a sequence handler borrows each accepted connection through acknowledgement.
- `net.resolve(host, port, .{ .allocator = allocator, .worker = &worker })` returns an address handoff. Take it with `list.take()` and release the addresses with `deinit()`. Numeric lookups bypass the worker. A running hostname query may delay cancellation or deadline completion until its blocking call returns.

## Receive datagrams

Use `bindDatagram` to acquire a socket ticket. From the socket view, send one message with `sendTo(bytes, peer)` and read one with `recvFrom(buffer)`.

`copied_len` is the length available in the caller's buffer. `truncated` reports a packet that did not fit. A length of zero may be an empty datagram. An unnamed Unix peer may have no source address. See the runnable [UDP tests](../tests/async_io.zig) and [Unix datagram tests](../tests/async_io_uring.zig).

See [backend configuration](io_uring.md) for SQ/CQ sizing and provided-buffer support.
