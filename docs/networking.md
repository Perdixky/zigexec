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

fn payload(frame: Stream.Message) []const u8 {
    return frame.payload;
}
fn echo(stream: Stream) ex.Pipeline(Stream.Messages, ex.pipe.Map(payload, .{}), Stream.MessageSink)
    .LetValue(Stream.ShutdownWrite, .{})
{
    return ex.pipeline(stream.messages(.{}), ex.pipe.map(payload, .{}), stream.messageSink())
        .letValue(stream.shutdownWrite(), .{});
}
fn printError(err: anyerror) void {
    std.debug.print("session error: {s}\n", .{@errorName(err)});
}

fn spawnOne(sessions: *ex.CountingScope, env: ex.Env, ticket: Listener.PendingTicket) !void {
    var pending = try ticket.take();
    errdefer pending.deinit();

    const session = pending.open()
        .letValue(echo, .{})
        .uponError(printError, .{});

    try ex.spawn(session, sessions.getToken(), env);
}

fn closeAndJoin(sessions: *ex.CountingScope) ex.CountingScope.Join {
    sessions.close();
    return sessions.join();
}
fn swallowJoinStopped() void {}
fn cancelAndJoinError(sessions: *ex.CountingScope, err: anyerror) ex.CountingScope.Join
    .UponStopped(swallowJoinStopped, .{})
    .LetValue(ex.JustError(.{}), .{})
{
    sessions.close();
    sessions.requestStop();
    return sessions.join().uponStopped(swallowJoinStopped, .{}).letValue(ex.justError(ex.Values(.{}), err), .{});
}
fn cancelAndJoinStopped(sessions: *ex.CountingScope) ex.CountingScope.Join
    .LetValue(ex.JustStopped(.{}), .{})
{
    sessions.close();
    sessions.requestStop();
    return sessions.join().letValue(ex.justStopped(ex.Values(.{})), .{});
}

fn run(ctx: *ex.IoUring, env: ex.Env) !void {
    var sessions: ex.CountingScope = .{};
    defer sessions.deinit();

    const accepting = ex.upstream()
        .letValue(Listener.acceptPending, .{})
        .then(spawnOne, .{ &sessions, env })
        .repeat()
        .letValue(closeAndJoin, .{&sessions})
        .letError(cancelAndJoinError, .{&sessions})
        .letStopped(cancelAndJoinStopped, .{&sessions});

    _ = try pc.listen(ctx, .{})
        .letValue(accepting, .{})
        .syncWait(env);
}
```

### Manage sessions

Set the port to `0` and read `listener.localEndpoint()` in a `.then(...)` stage to discover the assigned address. The senders from `pc.listen`, `pc.initiate` and `listener.accept` lend views and close the resource asynchronously during cleanup. Use `listenInto`, `initiateInto`, `acceptInto` or `pending.openInto` for external owners.

1. **Accept.** Use `listener.acceptPending()` for a one-shot ticket. Call `ticket.take()` in `then` and spawn `pending.open()` so a slow handshake stays off the accept loop.
2. **Limit concurrency.** If needed, call `permits.acquirePermit()` before accepting. Transfer with `permit_ticket.take()` and wrap the session in `permit.hold().letValue(pending.open(), .{}).letValue(...)` so the socket closes before the permit returns.
3. **Shut down.** Close admission with `sessions.close()`. On failure or cancellation, call `sessions.requestStop()`. Wait for every session with `sessions.join()`.

## Choose a buffer strategy

| Echo flag | Behavior per session |
|---|---|
| Default | Borrow a message and finish sending it before reading the next. |
| `--queued` | Run independent reads and writes with per-message allocation and a default queue of 64. |
| `--pooled` | Use the same queue with reusable message storage. |
| `--queue-capacity N` | Set the item limit in either queued mode. |
| `--provided-single` or `--multishot` | Use io_uring provided buffers on receive. |

`view.messagesOwned(.{})` allocates per message. `view.messagesOwnedWithPool(.{}, &pool)` copies the payload into reusable storage from an `ex.net.BufferPool`. Keep the pool and allocator alive until queues drain and all leases return. Power-of-two size classes span 64 B through 64 KiB. Larger messages go directly to the allocator. `max_per_class` limits idle blocks per class and `max_cached_bytes` caps their combined capacity. Active leases and allocator overhead are outside the budget.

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

`view.send(payload, message_context)` completes after the whole message is submitted to the local transport. `view.receive(&buffer, .{})` copies into `buffer` and yields a `Received` union (`.message`, `.fragment`, or `.eof`) on the value channel. With length-prefixed framing, `MessageBufferTooSmall` keeps the frame pending so you can retry with a larger buffer. `view.messages(.{})` borrows a message until its processing sender and cleanup complete. One receive or message source and one write can be active on the same connection. A second operation in either direction reports `ResourceBusy`.

`messages(.{})` returns a source and `messageSink()` accepts outgoing stream payloads. For datagrams, the sink accepts a complete `Message` with its peer metadata. Use `ex.pipe.identity()` to connect a datagram listener's messages directly to its sink. Serial delivery waits for send cleanup before handing out another message. After early success with `ex.pipe.take(n)`, the same connection can read any pending suffix.

For independent read and write progress, use `messagesOwned(.{})` and a session-local `ex.sync.channel(Stream.OwnedMessage, .{ .capacity = 64 })` chained with `.letValue(...)`. Feed `q.writer()` on the read branch and map `item.frame.payload` from `q.reader()` on the write branch. Ownership transfers on successful enqueue. Use `ex.whenAll(.{ read, write })` to wait for EOF to close the queue and for the writer to drain it. Use `read.finishWith(write)` (or `ex.finishWith(read, write)`) when the consumer can finish early and the reader must be canceled. The channel is automatically drained and destroyed during cleanup. Owned messages copy the payload and require independently stored metadata. See the [pipeline contracts](pipelines.md).

`receive` and `messages` share decoder state and pending input. `partial = true` allows partial frames with a stable `context.message_id` and `context.end_of_message` on the last fragment. To send a length-prefixed frame in parts, provide the same `message_id` for each send, `total_bytes` on the first part, and `end_of_message` on the last. A canceled stream write that may already have emitted bytes terminates the transport.

Use `.transport = .datagram` with `framing.datagram` for UDP or Unix datagrams. A bound listener's receive returns `event.message.context.peer`. Pass this address in `.peer` when replying. For streams, `view.shutdownWrite()` half-closes the write direction and sends TLS `close_notify` when secure. Reads can continue until the peer closes.

A custom stream framer declares `Metadata` and a connection-local `Decoder`. Its `decode` returns `framing.Progress(Metadata)` with a consumed count and borrowed payload, or the input needed to proceed. `eof` checks pending state. An optional `Outgoing` type with `encodeMessage` lets `send` accept typed messages and encode an inline prefix plus a borrowed body. Those encoders accept complete messages.
