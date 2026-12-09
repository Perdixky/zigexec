# Timers, channels, and permits

**English** · [简体中文](coordination.zh-CN.md) · [Documentation](README.md)

## Deadlines

Apply a relative timeout to a sender with `time.withTimeout`. For example, receive a message into a 16-byte slot and allow up to two seconds from start.

```zig
const Stream = @TypeOf(connection);
const Read = ex.time.WithTimeout(*ex.IoUring, Stream.Receive);
var buffer: [16]u8 = undefined;
var slot: Stream.Slot = .{ .storage = &buffer };
const read: Read = ex.time.withTimeout(ctx, connection.receive(&slot, .{}), 2 * std.time.ns_per_s);
const result = (try read.syncWait(.{})) orelse return;
if (result[0] != .eof) std.debug.print("read {d} bytes\n", .{slot.message.payload.len});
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

`time.ticks(ctx, period_ns)` creates a `time.Ticks(Context)` sequence. Apply an item sender pipeline with `seq.transformEach` and wait for the sequence with `seq.ignoreAllValues`. Each item includes the scheduled `Instant` and a count of missed periods. The schedule advances on a fixed timeline. A slow handler sees the missed count and processing resumes from the next period.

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

Use `sync.Semaphore.init(available, maximum)` when managing permits. `acquire()` returns a `sync.Semaphore.Acquire` sender and queues in FIFO order when none are free. Return a permit with `release()` only after a successful acquire. Cancelled waiters are removed from the queue.

## Bound blocking system calls

`io.Worker.init(allocator, threads, capacity)` bounds both executing and queued jobs. Directory enumeration and hostname resolution accept a worker. A full queue reports `WorkerQueueFull`. A stop request can prevent queued work from starting. Directory operations wait for an executing call to return. DNS can complete cancellation earlier because its blocking worker job owns its inputs and disposes of any late result. Keep the worker alive through its jobs and call `deinit` after they retire.
