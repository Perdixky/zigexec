# io_uring driver

**English** · [简体中文](io_uring.zh-CN.md) · [Documentation](README.md)

Use [networking](networking.md) or [file I/O](files.md) for application code. This page covers context setup and what the driver guarantees to operations.

## Create a context

```zig
const ctx = try ex.IoUring.init(std.heap.page_allocator, .{
    .entries = 64,
    .completion_entries = 256,
});
defer ctx.deinit();
const Io = ex.io.For(*ex.IoUring);
```

The thread that creates the context owns the ring. `init` starts no extra thread. On the owner, `sender.syncWait(env)` runs a private `RunLoop` that drives every ring created on that thread.

`entries` is the submission queue size, a power of two of at least 2. Optional `completion_entries` is a power of two at least as large as `entries`. If omitted, the kernel chooses the CQ size. The kernel may apply further limits. These settings size the kernel rings, while an `ex.sync.Semaphore` limits concurrent sessions when needed.

The context prefers deferred task running when supported and can fall back to a ring without those setup flags. It requires `IORING_FEAT_NODROP` and probes cancel-all support during initialization. Linux 5.19 introduced the cancel-all capability used by the driver. Provided-buffer and multishot support are checked separately.

### Registered sockets

`fixed_files` defaults to zero. A positive value allocates that many slots in the ring's registered file table. Setup errors propagate from `init`. Each stream listener can reuse one slot across successive accepts. Each plaintext `ByteStream` connection can use another slot for sends and receives, including multishot receives. A full table or a failed individual registration leaves that socket on its ordinary fd. Raw fd operations, TLS data and datagrams continue to use ordinary fds.

Size the table for the listeners and long-lived connections that share the ring. A server with one listener and 32 clients can use `.fixed_files = 33`. Registration and removal each cost a syscall, which can outweigh the savings on short connections. The table holds socket references independently of buffer ownership. Close or discard registered owners before destroying the context. The slot is returned after outstanding I/O and cancellation have retired, even if the process has already reused the original fd number.

## Drive the event loop

```zig
const Jobs = struct {
    fn start(context: *ex.IoUring, scope: ex.AsyncScopeToken) !void {
        try scope.spawn(ex.io.sleepFor(context, std.time.ns_per_ms));
        try scope.spawn(context.getScheduler().scheduleNop());
    }
};
_ = try ex.just(.{}).letAsyncScope(Jobs.start, .{ctx})
    .syncWait(.{ .allocator = std.heap.page_allocator });
```

The outer `syncWait` drives I/O while the [async scope](scopes.md) waits for its children and cleanup. With an explicit counting scope, use `scope.join().syncWait(env)`. For a manually connected operation, call `start()`, run `loop.run()` on the owner, and have the receiver call `loop.finish()` after cleanup. Blocking the owner on a condition variable or `Thread.join()` prevents it from delivering I/O completions.

## Choose a scheduling boundary

| API | Result type | Where the work goes |
|---|---|---|
| `ctx.getScheduler().schedule()` | `IoUring.Scheduler.Schedule` | The reactor's task queue |
| `ctx.getScheduler().scheduleNop()` | `IoUring.Scheduler.ScheduleNop` | A kernel NOP and its CQE |
| `Io.readSome(ctx, fd, buffer, offset)` | `Io.ReadSome` | A kernel I/O request |
| `sender.continuesOn(pool.getScheduler())` | `Sender.ContinuesOn(PoolScheduler)` | Delivery of completion on a separate pool |

The owner prepares SQEs directly and submits them in batches. Requests queue when the SQ fills. Other threads submit through an inbox and wake the owner when needed. Single requests such as `readSome`, `recv`, and `scheduleNop` deliver success on the owner. `ex.getCompletionScheduler(sender)` exposes that scheduler so `sender.onWith(pool.getScheduler(), expression)` can return to it after computation. `affine()` returns to the environment's start scheduler, supplied by `syncWait` by default. Validation errors and pre-start stops can complete on the submitting thread.

## Thread and CPU locality

The thread that created the ring drives it. Linux [chooses a CPU for that thread](https://codebrowser.dev/linux/linux/kernel/sched/fair.c.html#8519) and may move it as load changes. zigexec leaves the thread's allowed CPU set unchanged.

The [thread pool](../src/schedulers/thread_pool.zig) puts work submitted by one of its own workers on that worker's local queue. Idle workers can steal work. Submissions from outside the pool go to a shared queue. Returning to a pool with `affine()` therefore does not guarantee the same worker or CPU.

## Cancellation and shutdown

A stop request may cancel a queued request or ask the kernel to cancel an in-flight one. Once submitted, an operation retains its request storage until the target CQE and any associated cancellation CQE retire. A request that wins the race against cancellation can still report success.

Ordinary I/O started on its own reactor uses a [local watch](../src/backends/io_uring/cancellation.zig) when possible. A stop source records the ID of the first reactor to observe it. Subsequent requests read the stop state and link and unlink their watches on that thread. Plaintext reads and writes can watch both the parent and the connection's close token directly, avoiding a fresh merged source per request. Custom senders need no additional annotations.

The stopping thread asks the reactor to recheck tokens. No request pointer travels in the notification. The reactor coalesces notifications and scans its current watches, so a check costs linear time in the number of active watches. If an operation has already completed and its address has been reused, only the current operation's tokens can trigger cancellation. Explicit `StopCallback` registrations still run synchronously. Remote submissions and sources already bound to another reactor use the slot or callback path. TLS retains the resource guard's merged source.

Keep descriptors, addresses, and buffers valid until completion. Resource views can enforce this through [scoped ownership](lifetimes.md#io-handoffs). For raw fds, the caller coordinates close with outstanding I/O.

`ctx.shutdown()` can run on any thread. It rejects new work and requests cancellation of queued and in-flight I/O. Reactor tasks accepted before shutdown can still run. After all users retire, call `ctx.deinit()` on the owner outside the context's callbacks to drain remaining work and release the ring.

## Provided-buffer receive

Use `preferReceivePool` to attach a pool to a plaintext connection. Register it on its owning reactor and keep it alive until the chain finishes cleanup. High-level `receive(.{})` delivers an owned frame or EOF. It copies frames from provided buffers into independent storage so the reader can process further frames from the same buffer.

[RecvLoop.run](../src/backends/io_uring/recv_loop.zig) uses `letValue` to pass each borrowed slice to `handler.onBytes`. Its sender yields `false` to request another buffer or `true` to finish early. `repeatUntil` keeps [the receive operation](../src/backends/io_uring/recv_buffer.zig) connected between rounds. The handler can use the bytes through its cleanup. On early exit, `retire` waits for outstanding receives and buffer returns before completing the outer sender.

Multishot can deliver several receives per SQE while successful CQEs still carry `F_MORE`. When a request ends, the driver can issue another receive. Buffer exhaustion can use a private fallback buffer subject to `private_buffer_limit`. This budget and CQ capacity affect resource use independently. See the [CQ size measurements](../benchmarks/results/2026-12-06-recv-sequence.md).

## Troubleshooting and tests

- `InvalidRingSize` or `InvalidCompletionQueueSize` from init indicates an invalid queue size. Verify both settings before debugging the workload.
- `SystemOutdated` indicates that the ring is missing a required feature. A permission error can also come from a container or sandbox that blocks io_uring.
- `ContextClosed` on a new submission means the context is shutting down. Create and retain a context for the lifetime of its services.
- Run `zig build test-io` for kernel tests. For loopback echo and provided-buffer exhaustion use `zig build test-echo test-echo-multishot`, which also needs Python 3.

See the [public context implementation](../src/backends/io_uring/context.zig) and [kernel integration tests](../tests/io_uring.zig).
