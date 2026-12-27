# Networking

**English** · [简体中文](networking.zh-CN.md) · [Documentation](README.md)

Try the [byte-stream echo server](../examples/async_echo.zig) on a Linux host with io_uring. In another terminal, run `nc 127.0.0.1 9000` and type a line.

```sh
zig build run-async-echo -Dtls=false -- 9000
```

The walkthrough below uses length-prefixed messages. A client for that version needs to send a four-byte big-endian length before each payload.

## Configure and serve

A preconnection stores the endpoints, transport, security policy, and message format by value. Creating it performs no I/O. `Endpoint` can carry a hostname and numeric port, a concrete `Address`, or a Unix name. Use `Endpoint.host`, `ip4`, `ip6`, `unixPath`, or `unixAbstract` to build it. Resolve with `pc.resolve(ctx, .{ .worker = &worker })` when you need to inspect candidates before dialing. Take the candidate list in a continuation and call `deinit` on the owned list.

```zig
const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;
const format = net.framing.lengthPrefixed(.{ .prefix = .u32_be, .max_message_bytes = 64 * 1024 });
const pc = net.preconnection(.{
    .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 9000),
    .security = .plaintext,
}, format);
const P = @TypeOf(pc);
const Listener = P.ListenerView(*ex.IoUring);
const Stream = P.ConnectionView(*ex.IoUring);

fn more() bool {
    return false;
}

const Step = union(enum) {
    eof: ex.Just(.{bool}),
    send: Stream.Send.Then(more, .{}),
};

fn reply(stream: Stream, item: Stream.Borrowed) ex.VariantSender(Step) {
    const frame = item.frame() orelse return ex.variantSender(Step{ .eof = ex.just(true) });
    return ex.variantSender(Step{ .send = stream.send(frame.payload, .{}).then(more, .{}) });
}

const Echo = Stream.Receive.LetValue(reply, .{Stream}).RepeatUntil;
fn echo(stream: Stream) Echo.LetValue(Stream.ShutdownWrite, .{}) {
    return stream.receive(.{})
        .letValue(reply, .{stream})
        .repeatUntil()
        .letValue(stream.shutdownWrite(), .{});
}

fn logError(err: anyerror) void {
    std.debug.print("session error: {s}\n", .{@errorName(err)});
}

fn spawnOne(sessions: ex.AsyncScopeToken, ticket: Listener.PendingTicket) !void {
    var pending = try ticket.take();
    errdefer pending.deinit();
    try sessions.spawn(pending.open().letValue(echo, .{}).uponError(logError, .{}));
}

fn acceptLoop(sessions: ex.AsyncScopeToken, listener: Listener)
    Listener.AcceptPending.Then(spawnOne, .{ex.AsyncScopeToken}).Repeat
{
    return listener.acceptPending().then(spawnOne, .{sessions}).repeat();
}

fn run(ctx: *ex.IoUring, env: ex.Env) !void {
    _ = try pc.listen(ctx, .{}).letAsyncScope(acceptLoop, .{}).syncWait(env);
}
```

### Manage sessions

Set the port to `0` and read `listener.localEndpoint()` in a `.then(...)` stage to discover the assigned address. The senders from `pc.listen`, `pc.initiate` and `listener.accept` lend views and close the resource asynchronously during cleanup. Use `listenInto`, `initiateInto`, `acceptInto` or `pending.openInto` for external owners.

1. **Accept.** Use `listener.acceptPending()` for a one-shot ticket. Call `ticket.take()` in `then` and spawn `pending.open()` so a slow handshake stays off the accept loop.
2. **Limit concurrency.** If needed, call `permits.acquirePermit()` before accepting. Transfer with `permit_ticket.take()` and wrap the session in `permit.hold().letValue(pending.open(), .{}).letValue(...)` so the socket closes before the permit returns.
3. **Shutdown.** The scope waits for accepted sessions on success. Error or cancellation requests stop and waits for cleanup. The executable supports `--max-connections 128` to cap active sessions and `--sessions N` to end admission.

## Choose a buffer strategy

| Echo flag | Behavior per session |
|---|---|
| Default | Borrow a message and finish sending it before reading the next. |
| `--queued` | Run independent reads and writes with per-message allocation and a default queue of 64. |
| `--pooled` | Use the same queue with reusable message storage. |
| `--queue-capacity N` | Set the item limit in either queued mode. |
| `--provided-single` or `--multishot` | Use io_uring provided buffers on receive. |

`Stream.OwnedMessage.init(allocator, frame)` copies a frame into independent storage. `initFromPool(pool, frame)` reuses buffers. Call `hold()` to retain a lease through asynchronous cleanup. Keep the pool alive until all leases return.

`preferReceivePool` hints that the connection should use an io_uring provided buffer pool for plaintext reads. TLS falls back to ordinary reads. This kernel receive pool is independent of the message pool. `setReceivePool` remains an alias. If `Connection.adopt` rejects the framing configuration, the caller still owns the descriptor.

## Connect and select security

Create a preconnection with `.remote` set and run `pc.initiate(ctx, options)` (or `pc.initiateInto(ctx, &connection, options)` for an external owner). `.local` optionally binds the outgoing endpoint. Hostname lookups use the system resolver on the supplied worker. The build links libc for hostname resolution even with TLS disabled. For IPv6 literals, `Address.parse("fe80::1%lo", port)` resolves the interface name locally. Use an absolute `options.deadline` to bound resolution, each candidate attempt, and the handshake. Connections and resolution require an allocator in the receiver environment (`MissingAllocator` otherwise). For `*Into` variants, `ResourceBusy` means the external owner slot is not vacant, and a failed acquisition leaves it empty.

The default `.verified` client validates the original hostname or IP with OpenSSL and the system trust store. `.tls_client = &config` selects a `net.TlsClient` with a custom CA file or ALPN. `.tls_server = &config` selects a `net.TlsServer` with a certificate chain, private key, and optional ALPN. Keep these configurations and their borrowed strings alive for the senders that capture them and for any listener using them. A configured ALPN protocol is required in the negotiated session. Plaintext TCP, UDP, and Unix sockets use `.security = .plaintext`. TLS requires reliable IP streams and the OpenSSL provider. `-Dtls=false` disables the provider and secure requests report `TlsUnavailable`.

Each owner stays at one address until its close sender finishes. Close cancels and drains borrowed operations before releasing the descriptor and connection storage. After closing, discard the old views before reusing that owner. Keep the I/O context and any configured worker alive through their operations. A canceled blocking DNS lookup may outlive the sender, and its worker frees any late result.

## Send and receive

| Format | Delivery |
|---|---|
| `framing.lengthPrefixed` | Big-endian length followed by payload. Zero-length messages are valid. A frame above `max_message_bytes` terminates the stream. EOF inside a frame reports `IncompleteMessage`. |
| `framing.byteStream` | Bounded fragments of an unframed stream. `view.reader()` and `view.writer()` also support `ex.io.copy`. |
| `framing.datagram` | One native datagram per message, including empty packets. A truncated packet carries `context.truncated` and is consumed. |

`view.send(payload, message_context)` completes after the whole message is submitted to the local transport. One read and one write can run concurrently. Another operation in the same direction reports `ResourceBusy`.

Each receive yields one `.message`, `.fragment`, or `.eof`. Use `item.frame()` to handle messages and fragments together. Only EOF yields `null`, so an empty message or datagram is still a valid frame.

- `view.receive(.{})` yields a `Stream.Borrowed`. The connection saves `Env.allocator` when it opens and reuses receive storage allocated on demand. An adopted socket uses the allocator passed to `adopt`. Keep the allocator alive through connection close. The frame stays valid during downstream processing and cleanup. It expires when the receive operation resets or retires. Process it in `then` or `letValue` and copy any data needed beyond the round.
- `view.receiveInto(&buffer, .{})` writes into caller-owned storage and yields a `Stream.Received` that can be returned by `syncWait`. For length-prefixed messages, retry `MessageBufferTooSmall` with a larger buffer.

A successful receive consumes the frame even if the next sender fails or stops. In the example, each successful send yields `false` and EOF yields `true` to end `repeatUntil()`. Use `retire()` to release the borrow before starting a separate read in the same chain.

The queued example uses `whenAll` for two branches. The reader calls `queue.asyncPush(&item)` and closes the channel at EOF. The writer repeats `queue.asyncPop()` and treats `ChannelClosed` as a normal end. Both branches use an inline scheduler. See [queued echo](../examples/async_echo.zig).

`receive` and `receiveInto` share decoder state and pending input. `partial = true` allows partial frames with a stable `context.message_id` and `context.end_of_message` on the last fragment. To send a length-prefixed frame in parts, provide the same `message_id` for each send, `total_bytes` on the first part, and `end_of_message` on the last. A canceled stream write that may already have emitted bytes terminates the transport.

Use `.transport = .datagram` with `framing.datagram` for UDP or Unix datagrams. A bound listener's receive returns `event.message.context.peer`. Pass this address in `.peer` when replying. For streams, `view.shutdownWrite()` half-closes the write direction and sends TLS `close_notify` when secure. Reads can continue until the peer closes.

A custom stream framer declares `Metadata` and a connection-local `Decoder`. Its `decode` returns `framing.Progress(Metadata)` with a consumed count and borrowed payload, or the input needed to proceed. `eof` checks pending state. An optional `Outgoing` type with `encodeMessage` lets `send` accept typed messages and encode an inline prefix plus a borrowed body. Those encoders accept complete messages.
