# Migration guide

**English** · [简体中文](migration.zh-CN.md) · [Documentation](README.md)

## After v0.2.0 (unreleased)

**Breaking change.** `ex.pipe.chain` and `ex.pipe.Chain` have been removed. Write the stages in execution order, starting with the leftmost pipe.

| v0.2.0 | Development version |
|---|---|
| `ex.pipe.chain(ex.pipe.take(5), ex.pipe.chunk(3))` | `ex.pipe.take(5).chunk(3)` |
| `ex.pipe.Chain(ex.pipe.Take, ex.pipe.Chunk(3))` | `ex.pipe.Take.Chunk(3)` |

To insert a callback, use `through` with the [same captures as `then`](combinators.md#functions-and-callback-structs). Pass a function (`.through(time, .{2})`) or a struct type (`.through(Time, .{2})`) directly. For a custom cursor such as `Decode`, use `.through(Decode, .{})`. See [data pipelines](pipelines.md) for how stage order affects the output.

## Upgrading to 0.2

Start with the values that cross a queue or survive a callback. Version 0.2 checks more ownership rules at compile time, including handles nested inside other values.

### Choose a send operation

| What crosses the channel | Use | Who releases it? |
|---|---|---|
| An independent value such as `u32` | `channel.send(value)` | The value needs no release. |
| A `BufferLease` or `OwnedMessage` | `channel.sendOwned(&item)` | The receiver after admission, the caller if admission fails. |
| A borrowed slice in a pipeline | `channel.borrowedWriter()` | The owner keeps storage valid through delivery and cleanup. |

A send can wait for capacity. Keep the original handle at a stable address until completion. A canceled send that never entered the queue leaves the handle intact. See [moving an item into a channel](pipelines.md#moving-an-item-into-a-channel).

### Check the lifetime of each result

- **Batching.** Convert borrowed inputs into independent values before `chunk`.
- **Sharing.** Consume unique results before `split`. Check `ex.meta.isCloneable(S)` before cloning an associated sender.
- **Repeating.** Create a fresh sender for each transfer of ownership. A `sendOwned` operation can run only once.
- **Abandoning work.** Call `ex.discardSender(&sender)` once for unconnected work. Once connected, clean up the operation even if it never started.

The [ownership guide](lifetimes.md#unique-success-values) covers losing branches, stop requests and futures.

### Names and compatibility

| Existing name | Preferred in 0.2 |
|---|---|
| `ex.sender(source, pipe, sink)` | `ex.pipeline(source, pipe, sink)` |
| `ex.pipe.open` for POSIX pipes | `ex.io.pipe.open` |
| `setReceivePool` | `preferReceivePool` |

These aliases remain available. The receive pool is separate from the message pool used by [queued echo](networking.md#choose-a-buffer-strategy). Run `zig build test-all` and test both cancellation before admission and cleanup after a successful transfer.
