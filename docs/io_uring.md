# Async I/O on Linux

**English** · [简体中文](io_uring.zh-CN.md) · [Home](../README.md)

Start with the [scoped TCP echo server](../examples/async_echo.zig) or the [file I/O pipeline](../examples/io_uring.zig).

```sh
zig build run-io
zig build run-async-echo -- 9000
zig build run-async-echo -- 9000 --multishot
```

## Resources and ownership

Use `net.withListener`, `net.withConnection`, `fs.withFile`, or `fs.withDir` to run a sender against a borrowed view. The scope closes the resource after the handler’s sender finishes. Return values must remain valid after the view closes. A file opened independently inside `withDir` can be handed off to the caller.

For explicit ownership, `listen`, `dial`, `dialHost`, `accept`, `bindDatagram`, and `openFile` publish a one-shot ticket. Use `ticket.take(&owner)` in a continuation such as `then`. Initialize the owner at a stable address with `.{}`. `syncWait` can return ordinary values after that continuation. An untaken ticket is reclaimed when its operation is cleaned up.

Use `owner.view()` to borrow a live owner and run `owner.close()` to stop admitting borrows, cancel outstanding work, and close the fd after it retires. For raw fd interop, use `adopt(ctx, fd)` and `release()`. Release requires all borrows to have retired. See [operation lifetimes](lifetimes.md#stable-operation-storage) when connecting manually.

## Networking and sequences

- `net.Endpoint.parse(host, port)` handles numeric IPv4 and IPv6, including numeric IPv6 scope IDs. Use `unixPath` and `unixAbstract` for Unix addresses. The caller manages filesystem socket paths. A listener bound to port 0 reports its assigned address through `localEndpoint()`.
- `net.serve` manages the listener and connection sessions. Use `serveOn` for an existing listener view. `max_connections` bounds active sessions. A service stop drains its sessions while the I/O context remains available to other services. Use `.session_errors = .fail_fast` when a session error should stop the service.
- Pass `stream.chunks(.{})` or `listener.connections()` to `seq.forEach`. The handler returns a sender. Both its completion and cleanup finish before the item is retired. Chunk slices borrow receive buffers and may cross application message boundaries.
- Use `provided_buffers` on a service or `pool` on chunks to enable provided-buffer receive. The pool bounds queued items across connections. `private_buffer_limit` bounds 16 KiB fallback buffers. The reactor handles buffer return when a handler finishes on another scheduler.
- For UDP and Unix datagrams, `recvFrom` returns `copied_len`, an optional `peer`, and `truncated`. Empty packets are valid. `sendTo` sends one packet.

## Files, pipes, and byte transfers

Use `io.For(*Context)` or the functions in `io` for raw fds. `readSome` and `writeSome` may transfer fewer bytes than requested. `readExact` and `recvExact` return `UnexpectedEof` if EOF arrives before filling a nonempty buffer. `writeAll` and `sendAll` continue until the entire slice is sent or an error occurs. On error or stop, a prefix may already have transferred.

`FileView.readAt/writeAt` use explicit offsets. `readSome/writeSome` on the view use the current position. A `DirView` provides `statAt`, `renameAt`, `unlinkAt`, and `entries`. Directory enumeration uses a worker and caller-provided scratch space. Names are valid through item acknowledgement.

`pipe.open(ctx, &reader, &writer, options)` initializes two stable owners. `readable` and `writable` report readiness. A subsequent operation may still return `WouldBlock`. `io.copy` transfers through caller-provided scratch space and accepts an optional `max_bytes`.

## Timers and blocking work

- `sleepFor`, `sleepUntil`, and `time.Instant` use a monotonic clock. `withTimeout` measures its duration from start. `withDeadline` uses an absolute instant. The race drains both operations before returning `error.TimedOut`, the target result, or stopped. `ticks` reports the scheduled instant and how many periods were missed.
- `net.resolve` parses numeric addresses directly and sends hostname lookups to a bounded `io.Worker`. Take ownership of the addresses with `AddressList.take()` and release them with `Addresses.deinit()`. `dialHost` tries addresses in order under one deadline. A running lookup may extend cancellation or timeout completion until its blocking call returns.
- `sync.Semaphore` grants permits in FIFO order. `sync.Channel(T)` buffers a fixed number of values, rejects sends after close, and lets receivers drain buffered values. A successful empty optional means the closed channel is drained.

## Backend setup

Use a Linux kernel that supports io_uring and allows it for your process. The backend probes `IORING_FEAT_NODROP` and cancel-all support. Provided-buffer and multishot receive depend on kernel capabilities. Tune the submission and completion queues separately with `IoUring.Options.entries` and `completion_entries`.

`context.getScheduler().schedule()` queues work on the reactor. `scheduleNop()` submits a kernel NOP. Keep buffers and descriptors alive until completion. `shutdown()` stops admission and requests cancellation. `deinit()` joins the reactor, so call it from outside that reactor.

Run `zig build test-io` for kernel integration tests. `zig build test-echo test-echo-multishot` also requires Python 3 and permission to use loopback sockets.
