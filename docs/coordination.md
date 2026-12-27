# Timers, channels, and permits

**English** · [简体中文](coordination.zh-CN.md) · [Documentation](README.md)

A deadline bounds waiting time, a channel bounds queued values and a semaphore bounds concurrent users. Choose the limit that matches the resource under pressure.

## Deadlines

Apply a relative timeout to a sender with `.withTimeout(ctx, ns)` (or `time.withTimeout`). For example, receive a message into a 16-byte buffer and allow up to two seconds from start.

```zig
const Stream = @TypeOf(connection);
const Read = Stream.ReceiveInto.WithTimeout(*ex.IoUring);
var buffer: [16]u8 = undefined;
const read: Read = connection.receiveInto(&buffer, .{}).withTimeout(ctx, 2 * std.time.ns_per_s);
const result = (try read.syncWait(.{})) orelse return;
switch (result[0]) {
    .message, .fragment => |msg| std.debug.print("read {d} bytes\n", .{msg.payload.len}),
    .eof => {},
}
```

To share a deadline across steps, compute it once with `time.Instant.now().add(duration_ns)` and pass it to `time.withDeadline`. The instant uses a monotonic clock. `sleepFor(ctx, ns)` waits by duration and `sleepUntil(ctx, deadline)` waits by instant.

| Result | Meaning |
|---|---|
| Success tuple | The target won with a value. |
| `error.TimedOut` | The deadline won, or was already expired before start. |
| Stopped | The operation stopped, for example when the parent stop token won. |
| Other error | The target or timer failed with that error. |

The deadline wrapper waits for both sides to retire. A target blocked in a system call can delay that retirement. Keep borrowed buffers alive through completion. A timed-out or stopped I/O operation may already have transferred part of the payload.

## Periodic ticks

Keep `var timer = ex.time.timer(ctx, period_ns)` at a stable address. `timer.next()` returns a sender of `Tick` with the scheduled instant and number of missed periods. `timer.next().then(handle, .{}).repeatUntil()` stops when `handle` returns true. A slow handler stays on the same fixed timeline.

## Bound a queue or a shared resource

`sync.Channel(T)` and `sync.channel(T, options)` are zigexec bounded FIFO extensions. The latter returns a sender that owns the queue lifetime. Both use [the same implementation](../src/sync/channel.zig). C++26 [`<execution>`](https://eel.is/c++draft/execution.syn) has no `async_channel`. These operations follow the [non-waiting](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p0260r23.html#wording-concurrent-concept) and [asynchronous](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p0260r23.html#wording-async-concept) parts of the separate P0260R23 proposal with Zig error unions and explicit ownership. Use `syncWait` for a blocking wait. There are no dedicated blocking or `emplace` overloads.

```zig
var q = try ex.sync.Channel(u32).init(allocator, 32);
defer q.deinit();

try q.tryPush(21);
_ = try q.asyncPush(42).syncWait(.{});
q.close();
const first = try q.tryPop(); // 21
const second = (try q.asyncPop().syncWait(.{})).?[0]; // 42
```

| Operation | Success | Pending | Closed |
|---|---|---|---|
| `tryPush(item)` | `void` | `ChannelFull` or contention | `ChannelClosed` |
| `tryPop()` | `T` | `ChannelEmpty` or contention | `ChannelClosed` after draining |
| `asyncPush(item)` | Empty tuple | Waits for space | `ChannelClosed` |
| `asyncPop()` | One `T` | Waits for data | `ChannelClosed` after draining |

Pass `q.producer()` to writing tasks and `q.consumer()` to reading tasks. The producer offers `tryPush`, `asyncPush`, `send` and `sendOwned`. The consumer offers `tryPop`, `asyncPop` and `receive`. Both ends can call `capacity()`, `isClosed()` and `close()`. Closing either end closes the queue and leaves buffered items available to readers.

Both `Channel` and `ChannelView` expose these endpoints. Each holds one borrowed pointer. Copies share the queue's lifetime. For a manual queue, wait for all users to finish cleanup before calling `deinit()`. With `sync.channel`, finish all reads and writes inside the chain that holds the view. See the [echo example](../examples/async_echo.zig).

The `try` operations never wait for a lock or dispatch another waiter's callback. `ChannelBusy` indicates lock contention. `ChannelBusyAsync` means the operation would need to wake a waiter. Fall back to an async operation in this case, as retrying may never make progress. `isClosed()` gives a snapshot. `close()` is idempotent, rejects further pushes and wakes waiters. `capacity()` bounds buffered items only. Limit concurrent work, extracted messages and outstanding producers separately.

`asyncPush` and `asyncPop` deliver results through the receiver's start scheduler. `syncWait` provides one automatically. Set `start_scheduler` when connecting manually. Cancellation while waiting delivers stopped. Later cancellation cannot undo a committed transfer. If scheduling fails, the scheduler error propagates and the framework releases any undelivered owned result. `send`, `sendOwned` and `receive` retain inline completion. `receive` succeeds with `null` after the closed queue drains. For optional payloads, `asyncPop` distinguishes a stored `null` from closure.

Pass ordinary values directly. For `channel_owned` handles, use `tryPush(&item)` or `asyncPush(&item)` and keep the handle stable until completion. Only admission calls `take()`. A failed `tryPush` preserves the handle. A custom `take()` must avoid blocking and re-entry. Queue construction allocates the ring once. Each operation embeds its waiter. Once all users have retired, `deinit()` releases any unclaimed owned values. See the [queue tests](../tests/channel.zig) for ownership, contention, cancellation and closure.

Use `sync.Semaphore.init(available, maximum)` when managing permits. For scoped concurrency limits, prefer `acquirePermit()`: it yields a one-shot `PermitTicket` (`borrowed_result = true`) that automatically releases the permit on operation cleanup (value, error, or stopped) unless transferred to another task via `ticket.take()` and `permit.hold()`. For bare event gates (e.g. `init(0, 1)`), use `acquire()` and pair it with `release()`. Cancelled waiters are removed from the queue.

## Bound blocking system calls

`io.Worker.init(allocator, threads, capacity)` bounds both executing and queued jobs. Directory enumeration and hostname resolution accept a worker. A full queue reports `WorkerQueueFull`. A stop request can prevent queued work from starting. Directory operations wait for an executing call to return. DNS can complete cancellation earlier because its blocking worker job owns its inputs and disposes of any late result. Keep the worker alive through its jobs and call `deinit` after they retire.
