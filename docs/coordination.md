# Timers, channels, and permits

**English** · [简体中文](coordination.zh-CN.md) · [Documentation](README.md)

A deadline bounds waiting time, a channel bounds queued values and a semaphore bounds concurrent users. Choose the limit that matches the resource under pressure.

## Deadlines

Apply a relative timeout to a sender with `.withTimeout(ctx, ns)` (or `time.withTimeout`). For example, receive a message into a 16-byte buffer and allow up to two seconds from start.

```zig
const Stream = @TypeOf(connection);
const Read = Stream.Receive.WithTimeout(*ex.IoUring);
var buffer: [16]u8 = undefined;
const read: Read = connection.receive(&buffer, .{}).withTimeout(ctx, 2 * std.time.ns_per_s);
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

`time.ticks(ctx, period_ns)` creates a `time.Ticks(Context)` source. Use `ex.pipeline(ticks, ex.pipe.identity(), ex.sink.push(Handle, args))` to process each tick, or `ex.pipe.take(n)` to stop after n ticks. Each item includes the scheduled instant and the number of missed periods. A slow handler resumes on the same fixed timeline.

## Bound a queue or a shared resource

Create `sync.Channel(T)` with an allocator and positive capacity. A sender waits when the buffer is full, and a receiver waits while an open channel is empty. As with other senders, both operations can be composed with cancellation.

```zig
const Channel = ex.sync.Channel(u32);
var messages = try Channel.init(allocator, 2);
defer messages.deinit();

_ = try messages.send(0).syncWait(.{});
messages.close();
const receive: Channel.Receive = messages.receive();
const first = (try receive.syncWait(.{})).?[0]; // @as(?u32, 0)
const end = (try messages.receive().syncWait(.{})).?[0]; // null
```

Closing a channel rejects new sends and allows existing values to drain. The inner optional from `receive` represents a value or the drained channel. The optional from `syncWait` represents success or stopped. Retire all waiters and drain values before calling `deinit`.

Use `sync.Semaphore.init(available, maximum)` when managing permits. For scoped concurrency limits, prefer `acquirePermit()`: it yields a one-shot `PermitTicket` (`borrowed_result = true`) that automatically releases the permit on operation cleanup (value, error, or stopped) unless transferred to another task via `ticket.take()` and `permit.hold()`. For bare event gates (e.g. `init(0, 1)`), use `acquire()` and pair it with `release()`. Cancelled waiters are removed from the queue.

## Bound blocking system calls

`io.Worker.init(allocator, threads, capacity)` bounds both executing and queued jobs. Directory enumeration and hostname resolution accept a worker. A full queue reports `WorkerQueueFull`. A stop request can prevent queued work from starting. Directory operations wait for an executing call to return. DNS can complete cancellation earlier because its blocking worker job owns its inputs and disposes of any late result. Keep the worker alive through its jobs and call `deinit` after they retire.
