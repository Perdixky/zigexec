# io_uring backend

**English** · [简体中文](io_uring.zh-CN.md) · [Documentation](README.md)

Use [networking](networking.md) or [file I/O](files.md) for application code. This page covers context setup and what the backend guarantees to operations.

## Create a context

```zig
const ctx = try ex.IoUring.init(std.heap.page_allocator, .{
    .entries = 64,
    .completion_entries = 256,
});
defer ctx.deinit();
const Io = ex.io.For(*ex.IoUring);
```

One context owns one reactor thread. `entries` is the submission queue size, a power of two of at least 2. Optional `completion_entries` is a power of two at least as large as `entries`. If omitted, the kernel chooses the CQ size. The kernel may apply further limits. These settings size the kernel rings, while an `ex.sync.Semaphore` limits concurrent sessions when needed.

The context prefers deferred task running when supported and can fall back to a ring without those setup flags. It requires `IORING_FEAT_NODROP` and probes cancel-all support during initialization. Linux 5.19 introduced the cancel-all capability used by the backend. Provided-buffer and multishot support are checked separately.

## Choose a scheduling boundary

| API | Result type | Where the work goes |
|---|---|---|
| `ctx.getScheduler().schedule()` | `IoUring.Scheduler.Schedule` | The reactor's task queue |
| `ctx.getScheduler().scheduleNop()` | `IoUring.Scheduler.ScheduleNop` | A kernel NOP and its CQE |
| `Io.readSome(ctx, fd, buffer, offset)` | `Io.ReadSome` | A kernel I/O request |
| `sender.continuesOn(pool.getScheduler())` | `Sender.ContinuesOn(PoolScheduler)` | Delivery of completion on a separate pool |

Requests submitted by other threads wake the reactor. When the SQ is temporarily full, requests wait in the backend queue. The reactor drains CQEs and dispatches default I/O continuations. Move CPU-heavy work off the reactor if it could delay other completions.

## Cancellation and shutdown

A stop request may cancel a queued request or ask the kernel to cancel an in-flight one. Once submitted, an operation retains its request storage until the target CQE and any associated cancellation CQE retire. A request that wins the race against cancellation can still report success.

Ordinary I/O started on its own reactor uses a [local watch](../src/backends/io_uring/cancellation.zig) when possible. A stop source records the ID of the first reactor to observe it. Subsequent requests read the stop state and link and unlink their watches on that thread. Plaintext reads and writes can watch both the parent and the connection's close token directly, avoiding a fresh merged source per request. Custom senders need no additional annotations.

The stopping thread asks the reactor to recheck tokens. No request pointer travels in the notification. The reactor coalesces notifications and scans its current watches, so a check costs linear time in the number of active watches. If an operation has already completed and its address has been reused, only the current operation's tokens can trigger cancellation. Explicit `StopCallback` registrations still run synchronously. Remote submissions and sources already bound to another reactor use the slot or callback path. TLS retains the resource guard's merged source.

Keep descriptors, addresses, and buffers valid until completion. Resource views can enforce this through [scoped ownership](lifetimes.md#io-handoffs). For raw fds, the caller coordinates close with outstanding I/O.

`ctx.shutdown()` rejects new work and requests cancellation of queued and in-flight I/O. Reactor tasks accepted before shutdown can still run. `ctx.deinit()` joins the reactor and releases the ring, so call it from outside the reactor after its users have retired.

## Provided-buffer receive

Use `preferReceivePool` to attach a pool to a plaintext connection before calling `receive(.{})`. Register the pool on its owning reactor and keep it alive until the chain finishes cleanup. Each start of `receive` borrows one frame or reports EOF. Frames from the same provided buffer can be consumed in successive rounds. The reactor returns the buffer after the last borrow, even when the handler finishes on another scheduler.

[RecvLoop.run](../src/backends/io_uring/recv_loop.zig) uses `letValue` to pass each borrowed slice to `handler.onBytes`. Its sender yields `false` to request another buffer or `true` to finish early. `repeatUntil` keeps [the receive operation](../src/backends/io_uring/recv_buffer.zig) connected between rounds. The handler can use the bytes through its cleanup. On early exit, `retire` waits for outstanding receives and buffer returns before completing the outer sender.

Multishot can deliver several receives per SQE while successful CQEs still carry `F_MORE`. When a request ends, the backend can issue another receive. Buffer exhaustion can use a private fallback buffer subject to `private_buffer_limit`. This budget and CQ capacity affect resource use independently. See the [CQ size measurements](../benchmarks/results/2026-12-06-recv-sequence.md).

## Troubleshooting and tests

- `InvalidRingSize` or `InvalidCompletionQueueSize` from init indicates an invalid queue size. Verify both settings before debugging the workload.
- `SystemOutdated` indicates that the ring is missing a required feature. A permission error can also come from a container or sandbox that blocks io_uring.
- `ContextClosed` on a new submission means the context is shutting down. Create and retain a context for the lifetime of its services.
- Run `zig build test-io` for kernel tests. For loopback echo and provided-buffer exhaustion use `zig build test-echo test-echo-multishot`, which also needs Python 3.

See the [public context implementation](../src/backends/io_uring/context.zig) and [kernel integration tests](../tests/io_uring.zig).
