# API index

**English** · [简体中文](reference.zh-CN.md) · [Documentation](README.md)

Examples use `const ex = @import("zigexec");`. Start with the guide for a complete usage example. Use the source link to inspect exact types and signatures.

## Method and return type names

Use lower camel case to construct a sender, source or pipe and upper camel case to name its exact type in a return declaration or field. The `through` examples use the [function `time` and struct type `Time`](combinators.md#functions-and-callback-structs).

| Value expression | Return type |
|---|---|
| `stream.send(bytes, .{})` | `Stream.Send` |
| `ex.pipeline(source, pipe, sink)` / `ex.sender(source, pipe, sink)` | `ex.Pipeline(Source, Pipe, Sink)` |
| `ex.pipe.take(5).chunk(3)` | `ex.pipe.Take.Chunk(3)` |
| `ex.pipe.through(time, .{2})` | `ex.pipe.Through(time, .{u32})` |
| `ex.pipe.through(Time, .{2})` | `ex.pipe.Through(Time, .{})` |
| `listener.acceptPending()` | `Listener.AcceptPending` |
| `pending.open()` | `Listener.Pending.Open` |
| `listener.accept()` | `Listener.Accept` |
| `sessions.join()` | `ex.CountingScope.Join` |
| `ex.spawnFuture(work, token, env)` | `ex.SpawnFuture(Work, Token)` |
| `file.readAt(buffer, offset)` | `File.ReadAt` |
| `scheduler.schedule()` | `Scheduler.Schedule` |
| `channel.sendOwned(&item)` | `Channel.SendOwned` |
| `channel.receive()` | `Channel.Receive` |
| `ex.io.readable(ctx, fd)` | `ex.io.Readable(Context)` |
| `pc.initiate(ctx, options)` | `Preconnection.Initiate(Context)` |
| `connection.send(message, context)` | `Connection.View.Send` |
| `connection.messagesOwnedWithPool(options, &pool)` | `Connection.View.MessagesOwned` |
| `connection.messages(options)` | `Connection.View.Messages` |
| `work.withTimeout(ctx, ns)` | `Work.WithTimeout(Context)` |
| `work.retire()` | `Work.Retire` |

Here `Stream`, `Listener`, `File` and `Socket` are view types specialized for a context. A sender facade already exposes its implementation type through `.Implementation`. Consumers such as `syncWait` return ordinary results.

## Execution

| Need | API | Guide and source |
|---|---|---|
| Create a completion | `just`, `justError`, `justStopped` | [Composition](combinators.md) · [Exports](../src/root.zig) |
| Continue on a completion channel | `then`, `letValue`, `uponError`, `letError`, `uponStopped`, `letStopped` | [Composition](combinators.md) · [Fluent API](../src/execution/sender.zig) |
| Combine parallel work | `whenAll`, `whenAny`, `finishWith`, `retire` | [Composition](combinators.md#scheduling-and-concurrency) · [Exports](../src/root.zig) |
| Visit a range of indices | `bulk` | Runs each index on the upstream completion thread. [Implementation](../src/algorithms/bulk.zig) |
| Repeat work | `repeat`, `repeatUntil`, `getRepeatInlineRounds`, `setRepeatInlineRounds` | [Composition](combinators.md#scheduling-and-concurrency) · [Repeat](../src/algorithms/repeat.zig) |
| Schedule work | `schedule`, `startsOn`, `continuesOn`, `ThreadPool`, `RunLoop`, `InlineScheduler`, `TrampolineScheduler` | [Composition](combinators.md#scheduling-and-concurrency) · [Schedulers](../src/schedulers/) |
| Wait or connect manually | `syncWait`, `connectInto`, `Connection`, `cleanupOperation`, `cleanupSequence`, `discardSender` | [Operation storage](lifetimes.md#stable-operation-storage) · [Connection](../src/execution/connect.zig) |
| Read the environment or cancel | `readEnv`, `readAllocator`, `Env`, `UnstoppableEnv`, `StopSource`, `StopCallback`, `withStopToken` | [Cancellation](lifetimes.md#environment-and-cancellation) · [Environment](../src/execution/environment.zig) |
| Share a result or own tasks | `split`, `splitWithScheduler`, `CountingScope`, `SimpleCountingScope`, `spawn`, `spawnFuture`, `associate` | [Ownership](lifetimes.md#shared-work-and-scopes) · [Scopes](../src/scopes/) |

`ex.Values(.{T, U})` constructs a tuple type from field types. `meta.ValuesOf(S)` returns the whole success tuple type and `meta.ValueOf(S)` returns its only field type when the sender has exactly one value. `meta.OperationOf(S, R)` gives a sender's concrete operation type for receiver `R`. Use `meta.WaitResult(S)` for the corresponding `syncWait` return type. [Type queries](../src/meta.zig)

## I/O and coordination

| Namespace | Entry points | Guide and source |
|---|---|---|
| `ex.io` | Raw fd operations, `For`, `copy`, `readable`, `writable`, `Worker` | [Files and pipes](files.md) · [I/O exports](../src/io/root.zig) |
| `ex.net` | `Endpoint`, `Address`, `preconnection`, `framing`, `BufferPool`, `BufferLease`, `Received`, `MessageContext` | [Networking](networking.md) · [Network exports](../src/net/root.zig) |
| `ex.fs` | `File`, `Dir`, `open`, `openDir`, `openFile` | [File I/O](files.md) · [Filesystem exports](../src/fs/root.zig) |
| `ex.io.pipe` | `open`, `openInto`, `readable`, `writable`, `copy` | [Pipes](files.md#copy-and-poll) · [Pipe exports](../src/io/pipe.zig) |
| `ex.pipeline`, `ex.sender`, `ex.Port`, `ex.source`, `ex.sink` | `Pipeline`, `pull`, `push`, `fromSlice`, `fromPull`, `discard`, `count` | [Pipelines](pipelines.md) |
| `ex.pipe` | `identity`, `through`, `map`, `filter`, `take`, `chunk` | [Pipe stages](pipelines.md#trace-the-six-inputs) · [Source](../src/pipeline/pipe.zig) |
| `ex.time` | `Instant`, `sleepFor`, `sleepUntil`, `withTimeout`, `withDeadline`, `ticks` | [Timers](coordination.md#deadlines) · [Time exports](../src/time/root.zig) |
| `ex.sync` | `Channel(T)`, `ChannelView(T)`, `channel`, `Semaphore` | [Bounded queues and permits](coordination.md#bound-a-queue-or-a-shared-resource) · [Sync exports](../src/sync/root.zig) |
| `ex.IoUring` | `init`, `getScheduler`, `shutdown`, `deinit`, `ProvidedBufferPool`, `RecvSource` | [Backend](io_uring.md) · [Context](../src/backends/io_uring/context.zig) |

## Result shapes and common errors

| Result | When to expect it |
|---|---|
| `null` from `syncWait` | The sender completed with stopped. |
| `.{null}` as a successful channel receive | A closed channel was fully drained. |
| Zero bytes from stream or file read | EOF for a nonempty buffer. Datagram APIs also accept zero-length messages. |
| `UnexpectedEof` | An exact read reached EOF before filling a nonempty destination. |
| `WriteZero` | A full-write sender received zero progress before it finished. |
| `ResourceClosed` | A resource view cannot acquire a new borrow. |
| `ResourceAlreadyTaken` | The acquisition ticket has already handed off its resource. |
| `ResourceBusy` | An owner still has outstanding borrows, or the destination owner already holds a resource. |
| `TimedOut` | The deadline passed, or the underlying operation reported a timeout. |
| `WorkerQueueFull` | The blocking worker reached its admission capacity. |
| `MissingAllocator` | An operation required an allocator and found none in its environment. |
| `ContextClosed` | An io_uring context rejected a submission while shutting down. |

For real use cases, see the [integration tests](../tests/async_io_uring.zig) and [examples](../examples/).
