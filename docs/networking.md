# Networking

**English** · [简体中文](networking.zh-CN.md) · [Documentation](README.md)

## Configure and serve

A preconnection stores the endpoints, transport, security policy, and message format by value. Creating it performs no I/O. `Endpoint` can carry a hostname and numeric port, a concrete `Address`, or a Unix name. Use `Endpoint.host`, `ip4`, `ip6`, `unixPath`, or `unixAbstract` to build it. Resolve with `pc.resolve(ctx, .{ .worker = &worker })` when you need to inspect candidates before dialing. Take the candidate list in a continuation and call `deinit` on the owned list.

```zig
const ex = @import("zigexec");
const net = ex.net;
const format = net.framing.lengthPrefixed(.{ .prefix = .u32_be, .max_message_bytes = 64 * 1024 });
const pc = net.preconnection(.{
    .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 9000),
    .security = .plaintext,
}, format);
const P = @TypeOf(pc);
const Stream = P.Connection.View;

const Reply = struct {
    stream: Stream,
    pub fn call(self: @This(), frame: Stream.Message) Stream.Send {
        return self.stream.send(frame.payload, .{});
    }
};
const Echo = struct {
    const Writes = Stream.Messages.TransformEach(ex.Upstream.LetValue(Reply));
    pub fn call(_: @This(), stream: Stream) Writes.IgnoreAllValues {
        return stream.messages(.{}).transformEach(ex.upstream().letValue(Reply, .{stream})).ignoreAllValues();
    }
};

fn run(ctx: *ex.IoUring, env: ex.Env) !void {
    var listener: P.Listener = .{};
    _ = (try pc.listen(ctx, &listener, .{}).syncWait(env)) orelse return;
    defer _ = listener.close().syncWait(env) catch {};
    _ = try net.serve(listener.view(), .{ .max_connections = 256 }, Echo{}).syncWait(env);
}
```

Set the port to `0` to let the OS choose one. After `listen` succeeds, read it from `listener.localEndpoint()`. The `serve` sender owns admitted sessions and joins them on completion. The handler receives a borrowed connection view. `listener.view().accept(&connection)` is available when you manage session owners yourself.

Run the byte-stream [echo example](../examples/async_echo.zig) with `zig build run-async-echo -- 9000`. `--provided-single` and `--multishot` use provided buffers with the same message and echo code.

## Connect and select security

Create a preconnection with `.remote` set and run `pc.initiate(ctx, &connection, options)`. `.local` optionally binds the outgoing endpoint. Hostname lookups use the system resolver on the supplied worker. The build links libc for hostname resolution even with TLS disabled. For IPv6 literals, `Address.parse("fe80::1%lo", port)` resolves the interface name locally. Use an absolute `options.deadline` to bound resolution, each candidate attempt, and the handshake. `ResourceBusy` means an acquisition or close already owns the output slot, or the slot already holds an open resource. A failed acquisition leaves the slot empty.

The default `.verified` client validates the original hostname or IP with OpenSSL and the system trust store. `.tls_client = &config` selects a `net.TlsClient` with a custom CA file or ALPN. `.tls_server = &config` selects a `net.TlsServer` with a certificate chain, private key, and optional ALPN. Keep these configurations and their borrowed strings alive for the senders that capture them and for any listener using them. A configured ALPN protocol is required in the negotiated session. Plaintext TCP, UDP, and Unix sockets use `.security = .plaintext`. TLS requires reliable IP streams and the OpenSSL provider. `-Dtls=false` disables the provider and secure requests report `TlsUnavailable`.

Each owner stays at one address until its close sender finishes. Close cancels and drains borrowed operations before releasing the descriptor and connection storage. After closing, discard the old views before reusing that owner. Keep the I/O context and any configured worker alive through their operations. A canceled blocking DNS lookup may outlive the sender, and its worker frees any late result.

## Send and receive

| Format | Delivery |
|---|---|
| `framing.lengthPrefixed` | Big-endian length followed by payload. Zero-length messages are valid. A frame above `max_message_bytes` terminates the stream. EOF inside a frame reports `IncompleteMessage`. |
| `framing.byteStream` | Bounded fragments of an unframed stream. `view.reader()` and `view.writer()` also support `ex.io.copy`. |
| `framing.datagram` | One native datagram per message, including empty packets. A truncated packet carries `context.truncated` and is consumed. |

`view.send(payload, message_context)` completes after the whole message is submitted to the local transport. `view.receive(&slot, .{})` copies into `slot.storage` and reports `.message`, `.fragment`, or `.eof`. With length-prefixed framing, `MessageBufferTooSmall` keeps the frame pending so you can retry with a larger slot. `view.messages(.{})` borrows a message until its processing sender and cleanup complete. One receive or subscription and one write can be active on the same connection. A second operation in either direction reports `ResourceBusy`.

`receive` and `messages` share decoder state and pending input. `partial = true` allows partial frames with a stable `context.message_id` and `context.end_of_message` on the last fragment. To send a length-prefixed frame in parts, provide the same `message_id` for each send, `total_bytes` on the first part, and `end_of_message` on the last. A canceled stream write that may already have emitted bytes terminates the transport.

Use `.transport = .datagram` with `framing.datagram` for UDP or Unix datagrams. A bound listener's receive sets `slot.message.context.peer`. Pass this address in `.peer` when replying. For streams, `view.shutdownWrite()` half-closes the write direction and sends TLS `close_notify` when secure. Reads can continue until the peer closes.

A custom stream framer declares `Metadata` and a connection-local `Decoder`. Its `decode` returns `framing.Progress(Metadata)` with a consumed count and borrowed payload, or the input needed to proceed. `eof` checks pending state. An optional `Outgoing` type with `encodeMessage` lets `send` accept typed messages and encode an inline prefix plus a borrowed body. Those encoders accept complete messages.
