# Migration guide

**English** · [简体中文](migration.zh-CN.md) · [Documentation](README.md)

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

For caller-owned storage use `stream.receiveInto(&buffer, options)`. With `stream.receive(options)`, the connection reuses the allocator captured from the environment at open. The handler receives a `Stream.Borrowed` and returns a sender yielding `true` on `.eof`. Successful receives consume the frame automatically. See the [echo example](networking.md).

### Custom receivers and senders

Pass a mutable sender to `ex.connectInto(&operation, &sender, &receiver)` to transfer ownership. The receiver may destroy the operation immediately. Finish accessing operation storage before calling `setValue` or `setStopped`.

Combine success and failure handling in `pub fn setValue(self: *Self, result: Errors!ex.ValueRef(Values)) void`. Use `result catch |err|` to handle failures and keep `setStopped()`. Senders deliver errors with `self.receiver.setValue(err)`. Remove error capability and single-use flags. For ordinary scopes, `spawn` checks error sets at delivery sites. Handle possible failures with `uponError` or `letError` first. See the [receiver example](lifetimes.md#stable-operation-storage).

`repeat()` and `repeatUntil()` reuse a connected operation even when it has a cleanup hook. Move work that must happen between rounds into [`reset`](lifetimes.md#reusing-an-operation-in-repeat). Call `after.run()` once when an asynchronous reset finishes.

## Upgrading to 0.2

Start with the values that cross a queue or survive a callback. Version 0.2 checks more ownership rules at compile time, including handles nested inside other values.

### Choose a send operation

| What crosses the channel | Use | Who releases it? |
|---|---|---|
| An independent value such as `u32` | `channel.send(value)` | The value needs no release. |
| A `BufferLease` or `OwnedMessage` | `channel.sendOwned(&item)` | The receiver after admission, the caller if admission fails. |

A send can wait for capacity. Keep the original handle at a stable address until completion. A canceled send that never entered the queue leaves the handle intact.

### Check the lifetime of each result

- **Sharing.** Consume unique results before `split`. Check `ex.meta.isCloneable(S)` before cloning an associated sender.
- **Repeating.** Create a fresh sender for each transfer of ownership. A `sendOwned` operation can run only once.
- **Abandoning work.** Call `ex.discardSender(&sender)` once for unconnected work. Once connected, clean up the operation even if it never started.

The [ownership guide](lifetimes.md#unique-success-values) covers losing branches, stop requests and futures.

Use `preferReceivePool` to set the receive pool. The receive pool is separate from the message pool used by [queued echo](networking.md#choose-a-buffer-strategy). Run `zig build test-all` and test both cancellation before admission and cleanup after a successful transfer.
