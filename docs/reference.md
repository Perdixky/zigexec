# API index

**English** · [简体中文](reference.zh-CN.md) · [Documentation](README.md)

Examples use `const ex = @import("zigexec");`. Start with the guide for a complete usage example. Use the source link to inspect exact types and signatures.

## How the modules fit together

| Layer | Responsibility |
|---|---|
| [Execution core](../src/core.zig) | `protocol` and `execution` define how operations connect, start and complete. Algorithms such as `then` and `whenAll`, scopes and schedulers compose work. `sync` provides channels and semaphores. |
| [Linux components for applications](../src/root.zig) | `io` provides senders for reads and writes. `time` adds timers and timeouts. `fs` and `net` manage files, connections and messages. |
| [Linux driver](io_uring.md) | `IoUring` manages submission and completion queues, wakeups and cancellation. The application creates and owns the context. |

Custom device senders can use the [execution core on its own](getting_started.md#use-the-execution-core-on-its-own).

## Method and return type names

Use lower camel case to construct a sender and upper camel case for its type.

| Value expression | Return type |
|---|---|
| `ex.sequence(.{ a, b })` | `ex.Sequence(.{ A, B })` |
| `ex.variantSender(choice)` | `ex.VariantSender(Choice)` |
| `ex.unlessStopRequested()` | `ex.UnlessStopRequested` |
| `stream.send(bytes, .{})` | `Stream.Send` |
| `work.letAsyncScope(run, .{})` | `Work.LetAsyncScope(run, .{})` |
| `work.on(scheduler)` | `Work.On(Scheduler)` |
| `work.onWith(scheduler, expression)` | `Work.OnWith(Scheduler, Expression)` |
| `work.unstoppable()` | `Work.Unstoppable` |
| `work.stoppedAsOptional()` | `Work.StoppedAsOptional` |
| `listener.acceptPending()` | `Listener.AcceptPending` |
| `pending.open()` | `Listener.Pending.Open` |
| `listener.accept()` | `Listener.Accept` |
| `sessions.join()` | `ex.CountingScope.Join` |
| `ex.spawnFuture(work, token, env)` | `ex.SpawnFuture(Work, Token)` |
| `file.readAt(buffer, offset)` | `File.ReadAt` |
| `scheduler.schedule()` | `Scheduler.Schedule` |
| `channel.producer()` | `Channel.Producer` |
| `channel.consumer()` | `Channel.Consumer` |
| `channel.sendOwned(&item)` | `Channel.SendOwned` |
| `channel.receive()` | `Channel.Receive` |
| `channel.asyncPush(item)` | `Channel.AsyncPush` |
| `channel.asyncPop()` | `Channel.AsyncPop` |
| `channel.tryPush(item)` | `Channel.TryPushError!void` |
| `channel.tryPop()` | `Channel.TryPopError!T` |
| `ex.io.readable(ctx, fd)` | `ex.io.Readable(Context)` |
| `pc.initiate(ctx, options)` | `Preconnection.Initiate(Context)` |
| `connection.send(message, context)` | `Connection.View.Send` |
| `connection.receive(.{})` | `Stream.Receive` |
| `connection.receiveInto(&buffer, .{})` | `Stream.ReceiveInto` |
| `work.withTimeout(ctx, ns)` | `Work.WithTimeout(Context)` |
| `work.retire()` | `Work.Retire` |

Here `Stream`, `Listener`, `File` and `Socket` are view types specialized for a context. A sender facade already exposes its implementation type through `.Implementation`. Consumers such as `syncWait` return ordinary results.

## Contracts for custom types

Use `const protocol = ex.protocol;` for [contracts](../src/protocol/root.zig) and `const execution = ex.execution;` for [execution tools](../src/execution/root.zig). The table lists members of each submodule. Generic type computations live in `ex.meta`.

| Submodule | Common members | Source |
|---|---|---|
| `protocol.sender` | `isSender`, `isCloneable`, `ValuesOf`, `ValueOf`, `WaitResult` | [sender.zig](../src/protocol/sender.zig) |
| `protocol.completion_behavior` | `ChannelOf(S, E, .err)`, `timing(S, E)`, `affinity(S, E)`, `topology(S, E)`, `CompletionBehaviorOf(S)` | [completion_behavior.zig](../src/protocol/completion_behavior.zig) · [Completion properties](lifetimes.md#timing-affinity-and-topology) |
| `protocol.receiver` | `EnvOf` | [receiver.zig](../src/protocol/receiver.zig) |
| `protocol.operation` | `OperationOf`, `ChildOf`, `isOperation`, `hasReset`, `hasDeinit` | [operation.zig](../src/protocol/operation.zig) |
| `protocol.completion` | `Completion` | [completion.zig](../src/protocol/completion.zig) |
| `protocol.environment` | `Env`, `UnstoppableEnv`, `Environment`, `StartSchedulerOf` | [environment.zig](../src/protocol/environment.zig) |
| `protocol.stop_token` | `StopSource`, `StopToken`, `NeverStopToken`, `StopCallback` | [stop_token.zig](../src/protocol/stop_token.zig) |
| `protocol.callback` | `CallResult` | [callback.zig](../src/protocol/callback.zig) |
| `protocol.scope` | `isScopeToken`, `isScopeAssociation` | [scope.zig](../src/protocol/scope.zig) |
| `protocol.scheduler` | `ScheduleOf`, `hasSubmit`, `hasCompletionScheduler`, `CompletionScheduler` | [scheduler.zig](../src/protocol/scheduler.zig) |
| `protocol.ownership` | `containsOwned`, `isIndependent`, `isTransferable` | [ownership.zig](../src/protocol/ownership.zig) |
| `execution.sender` | `Sender`, `asSender` | [sender.zig](../src/execution/sender.zig) |
| `execution.receiver` | `Receiver`, `StopCallbackFor`, `connectChild` | [receiver.zig](../src/execution/receiver.zig) |
| `execution.connect` | `Connection`, `connectInto`, `start` | [connect.zig](../src/execution/connect.zig) |
| `execution.cleanup` | `onDeinit`, `cleanupOperation`, `resetOperation`, `discardSender`, `ResetResult`, `DeinitResult` | [cleanup.zig](../src/execution/cleanup.zig) |
| `execution.ownership` | `moveValue`, `discardOwned` | [ownership.zig](../src/execution/ownership.zig) |
| `execution.child_slot` | `ConnectedChild`, `DeferredChild`, `DynamicChild`, `RetiringChild` | [child_slot.zig](../src/execution/child_slot.zig) |
| `ex.io.protocol` | `JobValues`, `ReadSomeOf`, `WriteAllOf`, `OnBytesOf` | [Blocking jobs and byte streams](../src/io/protocol.zig) |
| `ex.net.protocol` | `Metadata`, `Decoder`, `Outgoing` | [Framing contracts](../src/net/protocol.zig) |

## Execution

| Need | API | Guide and source |
|---|---|---|
| Create a completion | `just`, `justError`, `justStopped` | [Composition](combinators.md) · [Exports](../src/root.zig) |
| Continue on a completion channel | `then`, `letValue`, `uponError`, `letError`, `uponStopped`, `letStopped`, `stoppedAsError`, `stoppedAsOptional` | [Composition](combinators.md) · [Fluent API](../src/execution/sender.zig) |
| Order steps or select a branch | `sequence`, `variantSender`, `unlessStopRequested` | [Ordered steps and runtime choices](combinators.md#ordered-steps-and-runtime-choices) · [Tests](../tests/sequence.zig) |
| Combine parallel work | `whenAll`, `whenAny`, `intoVariant`, `whenAllWithVariant`, `finishWith`, `retire` | [Composition](combinators.md#scheduling-and-concurrency) · [Exports](../src/root.zig) |
| Process an index range | `bulk`, `bulkChunked`, `bulkUnchunked`, `parallel`, `sequenced` | [Execution policies](scopes.md) |
| Repeat work | `repeat`, `repeatUntil`, `getRepeatInlineRounds`, `setRepeatInlineRounds` | [Composition](combinators.md#scheduling-and-concurrency) · [Repeat](../src/algorithms/repeat.zig) |
| Schedule work | `schedule`, `startsOn`, `continuesOn`, `ThreadPool`, `RunLoop`, `InlineScheduler`, `TrampolineScheduler`, `scheduleFrom`, `on`, `onWith`, `getCompletionScheduler`, `affine` | [Composition](combinators.md#scheduling-and-concurrency) · [Schedulers](../src/schedulers/) |
| Inspect operation hooks | `protocol.operation.hasReset(Op)`, `protocol.operation.hasDeinit(Op)`, `execution.cleanup.ResetResult(Op)`, `execution.cleanup.DeinitResult(Op)` | [Lifecycle senders](lifetimes.md#lifecycle-senders) · [Implementation](../src/protocol/operation.zig) |
| Compose lifecycle hooks | `execution.cleanup.resetOperation`, `execution.cleanup.resetOperations`, `execution.cleanup.cleanupOperation`, `execution.cleanup.cleanupOperations`, `execution.cleanup.ResetResult`, `execution.cleanup.ResetAllResult`, `execution.cleanup.DeinitResult`, `execution.cleanup.DeinitAllResult` | [Composing child operations](lifetimes.md#composing-child-operations) |
| Wait or connect manually | `syncWait`, `syncWaitWithVariant`, `execution.connect.connectInto`, `execution.connect.Connection`, `execution.cleanup.discardSender` | [Operation storage](lifetimes.md#stable-operation-storage) · [Connection](../src/execution/connect.zig) |
| Read the environment or cancel | `readEnv`, `readAllocator`, `protocol.environment.Environment`, `protocol.environment.StartSchedulerOf`, `protocol.environment.Env`, `protocol.environment.UnstoppableEnv`, `protocol.stop_token.StopSource`, `protocol.stop_token.StopCallback`, `withStopToken`, `writeEnv`, `unstoppable` | [Cancellation](lifetimes.md#environment-and-cancellation) · [Environment](../src/protocol/environment.zig) |
| Share a result or own tasks | `split`, `splitWithScheduler`, `CountingScope`, `SimpleCountingScope`, `spawn`, `spawnFuture`, `associate`, `letAsyncScope`, `AsyncScopeToken` | [Ownership](lifetimes.md#shared-work-and-scopes) · [Scopes](../src/scopes/) |

`ex.Values(.{T, U})` constructs a tuple type from field types. `protocol.sender.ValuesOf(S)` returns the whole success tuple type and `protocol.sender.ValueOf(S)` returns its only field type when the sender has exactly one value. `protocol.operation.OperationOf(S, R)` gives a sender's concrete operation type for receiver `R`. Use `protocol.sender.WaitResult(S)` for the corresponding `syncWait` return type. [Type queries](../src/protocol/root.zig)

Inside a generic `setValue`, use `ex.meta.canError(@TypeOf(result))` to check the delivered result type at compile time. Plain values and `error{}!T` give `false`. Nonempty error sets, `anyerror` and their error unions give `true`. Use `ex.meta.ErrorSet(T)` for the outer error set. Error unions nested in a success tuple remain ordinary data.

## I/O and coordination

| Namespace | Entry points | Guide and source |
|---|---|---|
| `ex.io` | Raw fd operations, `For`, `copy`, `readable`, `writable`, `Worker` | [Files and pipes](files.md) · [I/O exports](../src/io/root.zig) |
| `ex.net` | `Endpoint`, `Address`, `preconnection`, `framing`, `BufferPool`, `BufferLease`, `Received`, `MessageContext` | [Networking](networking.md) · [Network exports](../src/net/root.zig) |
| `ex.fs` | `File`, `Dir`, `open`, `openDir`, `openFile` | [File I/O](files.md) · [Filesystem exports](../src/fs/root.zig) |
| `ex.io.pipe` | `open`, `openInto`, `readable`, `writable`, `copy` | [Pipes](files.md#copy-and-poll) · [Pipe exports](../src/io/pipe.zig) |
| `ex.time` | `Instant`, `sleepFor`, `sleepUntil`, `withTimeout`, `withDeadline`, `timer` | [Timers](coordination.md#deadlines) · [Time exports](../src/time/root.zig) |
| `ex.sync` | `Channel(T)`, `channel`, `Semaphore` | [Bounded queues and permits](coordination.md#bound-a-queue-or-a-shared-resource) · [Sync exports](../src/sync/root.zig) |
| `ex.IoUring` | `init`, `getScheduler`, `shutdown`, `deinit`, `ProvidedBufferPool`, `RecvLoop` | [Driver](io_uring.md) · [Context](../src/backends/io_uring/context.zig) |

## Result shapes and common errors

| Result | When to expect it |
|---|---|
| `null` from `syncWait` | The sender completed with stopped. |
| `.{null}` from `channel.receive()` | A closed channel was fully drained. |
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
