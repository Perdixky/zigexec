# Migration guide

**English** · [简体中文](migration.zh-CN.md) · [Documentation](README.md)

## Upgrading to v0.4.0

**Drive io_uring on the thread that created the context.** `IoUring.init` no longer starts a reactor thread. Call `sender.syncWait(env)` on the creating thread or run a [`RunLoop`](io_uring.md#drive-the-event-loop) there for manually started operations. Blocking that thread on a condition variable or `Thread.join()` can stall I/O. Call `ctx.deinit()` on the same thread outside callbacks.

**Integrate devices through senders.** The `Backend`, `RequestOf` and `Cancellation` declarations have been removed from `ex.io.protocol`. Define `Values`, `Operation(R)` and `connectInto`, start the device in the operation's `start` method and notify the receiver on completion. See the [simulated device](../tests/device_sender.zig). The `ex.io.Description` and `ex.io.Result` types and the `IoUring` methods `submit` and `cancel` are specific to Linux I/O.

`IoUring` no longer exposes `IoCancellation` or `getIoCompletionScheduler`. Use `context.getScheduler()` for the scheduler or `ex.getCompletionScheduler(sender)` for a sender that reports one. Fluent timeouts with `*ex.IoUring` keep the same syntax. Test doubles used with `work.withTimeout` or `work.withDeadline` need the corresponding method. The latter also needs an `Instant` type. See the [test example](../tests/io.zig).

**Import contracts and execution tools from their submodules.** `ex.protocol` and `ex.execution` expose only submodules. Flat aliases have been removed. Algorithms such as `ex.just` and `ex.whenAll` keep their existing names. Introduce short names at the import site.

```zig
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const Env = ex.protocol.environment.Env;
const OperationOf = ex.protocol.operation.OperationOf;
const Receiver = ex.execution.receiver.Receiver;
const connect = ex.execution.connect;
const cleanup = ex.execution.cleanup;
```

For manual connections use `connect.Connection(S, R)`, `connect.connectInto(&op, &sender, receiver)` and `connect.start(&op)`. Finish with `cleanup.cleanupOperation(&op)`. Wrap a custom sender with `ex.execution.sender.asSender` for fluent composition. Other queries follow the same pattern, such as `ex.protocol.callback.CallResult`. Generic type computations remain in `ex.meta`. See the [submodule index](reference.md#contracts-for-custom-types).

Remove `can_clone`, `needs_discard` and `forwards_value_scheduler`. Provide the applicable `clone`, `discard` or `getCompletionScheduler` method directly. Conditional implementations can use `pub const clone = if (allowed) copy else null;`. Types that relied solely on `owned_value` need a `move(*T) T` or `deinit(*T) void` method. Remove lifetime markers. Results must survive producer cleanup. Keep `channel_owned` for explicit channel transfer.

**Completion behavior moved to `ex.protocol.completion_behavior`.** Declare `timing`, `affinity` and `topology` inside the sender's `pub const CompletionBehavior = struct { ... };`. Use public constants for fixed guarantees and a function of the same name for each environment-dependent guarantee, such as `pub fn timing(comptime E: type) behavior.Timing`. Queries ignore the old top-level declarations. Use the local `behavior` name for the enums and queries, including `behavior.timing(S, E)` and `behavior.isInline(S, E)`. See [completion properties](lifetimes.md#timing-affinity-and-topology).

Override common declarations in `value`, `err` or `stopped`. Query a single channel with `behavior.ChannelOf(S, E, .err)`. Replace the old `InlineCompletion` shorthand with explicit `timing = .synchronous` and `affinity = .same_thread` declarations.

**Start schedulers keep their concrete types.** Pass `.{ .start_scheduler = scheduler }` directly. In generic operations use `ex.protocol.environment.StartSchedulerOf(ex.protocol.receiver.EnvOf(R))` to derive the scheduler type in place of a hard-coded `ex.StartScheduler.Schedule`. Check `@FieldType(E, "stop_token")` for cancellation support because several environments can use `NeverStopToken`.

**Breaking change for operation hooks.** Replace `deinitAsync(after)` and `cleanup(after)` with `deinit()`. Replace `reset(after)` with `reset()`. Each hook takes only a mutable self pointer and returns `void` or a sender that succeeds with an empty tuple. Remove manual continuation calls. Handle errors and stopped completions inside the sender. Remove the old lifecycle flags and omit unused hooks. Use `ex.protocol.operation.hasReset(Op)` and `ex.protocol.operation.hasDeinit(Op)` to check for work. Compare `cleanup.ResetResult(Op)` and `cleanup.DeinitResult(Op)` with `void` to determine whether a sender must be driven. Generic callers can use `cleanup.cleanupOperation(&op)` even when `op.deinit()` is unavailable. See [lifecycle senders](lifetimes.md#lifecycle-senders).

Manual cleanup follows the same rule. Pass only the operation or tuple to `cleanup.cleanupOperation` or `cleanup.cleanupOperations`. Remove callback arguments and explicit cleanup storage fields. For ordered cleanup, use `cleanup.cleanupOperations(.{ &a, &b })`. If it returns a sender, compose with `.then(...)` or use `.syncWait(.{})` at a blocking boundary.

**Custom combinators must forward lifecycle hooks explicitly.** Remove the old list of child field names. Call `cleanup.resetOperation` or `cleanup.resetOperations` from `reset()` and `cleanup.cleanupOperation` or `cleanup.cleanupOperations` from `deinit()`. Omitting a call skips that child. See [Composing child operations](lifetimes.md#composing-child-operations).

## Upgrading to v0.3.0

Use the Zig 0.18 development build pinned in [`.zigversion`](../.zigversion) with the LLVM backend. The source, sink and pipe APIs have been removed. Use `sequence` or `sequenceLast` for a fixed series of steps and `repeatUntil` for a loop. Both `whenAll` and `whenAllWithVariant` require at least two inputs. Run a single sender directly.

| Need | Replacement |
|---|---|
| Read another item | `receive()` or `next()` followed by `then(...).repeatUntil()` |
| Run a dynamic group | `letAsyncScope` and `token.spawn(work)` |
| Bound queued work | `sync.Channel(T)` with `send` or `sendOwned` and `receive` |
| Listen for frames | `stream.receive(options).letValue(handler, args).repeatUntil()` |
| Visit a directory or wait for a tick | Keep `var cursor = dir.entries(options)` or the timer at a stable address and call `next()` |
| Use an operating-system pipe | `ex.io.pipe.open` |

Use `stream.receiveInto(&buffer, options)` for caller storage. With `stream.receive(options)` the callback receives `Stream.OwnedReceive`. The `use` and `Use` adaptors have been removed. Use `then` for synchronous consumption or `letValue` for asynchronous work and [arrange cleanup explicitly](lifetimes.md#io-handoffs). Accept `Permit`, `Pending` and `Channel(T)` directly for permits, accepted sockets and queues.

Replace `OwnedMessage.initFromPool(&pool, frame)` with `OwnedMessage.init(pool.allocator(), frame)` and `BufferLease.dupePool(&pool, bytes)` with `BufferLease.dupeAllocator(pool.allocator(), bytes)`. Pooled leases now use `.allocator` in `BufferLease.Source`. The pool's backing allocator field is now `backing_allocator`. Keep the [pool alive](networking.md#choose-a-buffer-strategy) until all users release their storage.

### Custom receivers and senders

Pass a mutable sender to `ex.execution.connect.connectInto(&operation, &sender, &receiver)` to transfer ownership. The receiver may destroy the operation immediately. Finish accessing operation storage before calling `setValue` or `setStopped`.

Combine success and failure handling in `pub fn setValue(self: *Self, result: Errors!Values) void`. Use `result catch |err|` to handle failures and keep `setStopped()`.

Send the success tuple by value with `self.receiver.setValue(.{value})` and errors with `self.receiver.setValue(err)`. Remove tuple pointer parameters and any storage used only to give a tuple a stable address. Forward `result` unchanged. When moving an owned tuple out of storage that will be cleaned up, call `ex.execution.ownership.moveValue(&self.output)` at the producer.

Remove error capability and single-use flags. For ordinary scopes, `spawn` checks error sets at delivery sites. Handle possible failures with `uponError` or `letError` first. See the [receiver example](lifetimes.md#stable-operation-storage).

`repeat()` and `repeatUntil()` reuse a connected operation even when it has a cleanup hook. Move work that must happen between rounds into [`reset`](lifetimes.md#reusing-an-operation-in-repeat).

## Upgrading to 0.2

Start with the values that cross a queue or survive a callback. Version 0.2 checks more ownership rules at compile time, including handles nested inside other values.

### Choose a send operation

| What crosses the channel | Use | Who releases it? |
|---|---|---|
| An independent value such as `u32` | `channel.send(value)` | The value needs no release. |
| A `BufferLease` or `OwnedMessage` | `channel.sendOwned(&item)` | The receiver after admission, the caller if admission fails. |

A send can wait for capacity. Keep the original handle at a stable address until completion. A canceled send that never entered the queue leaves the handle intact.

### Check the lifetime of each result

- **Sharing.** Consume unique results before `split`. Check `ex.protocol.sender.isCloneable(S)` before cloning an associated sender.
- **Repeating.** Create a fresh sender for each transfer of ownership. A `sendOwned` operation can run only once.
- **Abandoning work.** Call `ex.execution.cleanup.discardSender(&sender)` once for unconnected work. Once connected, clean up the operation even if it never started.

The [ownership guide](lifetimes.md#unique-success-values) covers losing branches, stop requests and futures.

Use `preferReceivePool` to set the receive pool. The receive pool is separate from the message pool used by [queued echo](networking.md#choose-a-buffer-strategy). Run `zig build test-all` and test both cancellation before admission and cleanup after a successful transfer.
