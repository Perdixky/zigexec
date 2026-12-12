# Data pipelines

**English** · [简体中文](pipelines.zh-CN.md) · [Documentation](README.md)

`ex.pipeline(source, pipe, sink)` builds an ordinary sender. Construction and connection do not start I/O. Each operation starts with its own source, pipe cursor, and sink state. The sink decides the success values for the entire operation.

```zig
const input = ex.source.fromSlice(u32, &.{ 1, 2, 3, 4, 5, 6 });
const first_five = ex.pipe.chain(ex.pipe.take(5), ex.pipe.chunk(3));
const batches = try ex.pipeline(input, first_five, ex.sink.count()).syncWait(.{});
// Success is .{2}, from a batch of three and a tail of two.
```

## Trace the six inputs

| Stage | Output |
|---|---|
| `fromSlice` | Offers 1 through 6 in order. |
| `take(5)` | Passes only the first five values to the next stage. |
| `chunk(3)` | Delivers `[1, 2, 3]` and flushes `[4, 5]` at end of input. |
| `count()` | Counts batches, giving `2`. |

Use `ex.pipe.chain` to compose transforms in order. Both `map` and `filter` support fallible synchronous callbacks. A `chunk(n)` stores up to n independent values inline, so map borrowed slices or pointers to independent values first. Use `ex.sink.discard()` for an empty result.

## Implement custom components

The endpoints `ex.source.pull` and `ex.sink.push` correspond to `ex.Port.pull` and `ex.Port.push`. Synchronous callbacks return `?T` or `!?T` for pull and `void` or `!void` for push. Asynchronous callbacks return `Sender` or `!Sender`. Both accept functions with captures and stateful structs taking `self: *@This()`.

| Component | Contract |
|---|---|
| Source | Declares `Item` and `feed(consumer)`, which returns a sender with the success values of `consumer.finish()`. Deliver each actual item through `consumer.push(item)`. Wait for that sender and its cleanup. Its one `ex.source.Flow` value is `.more` or `.end_input`. On EOF or `.end_input`, return the result of `consumer.finish()`. Forward errors and stops without calling finish. A source can optionally consult `consumer.wantsInput()` before a read. |
| Pipe | Declares `State(Input)` and `init(Input)`. The cursor declares `Output` and implements `accept(input)`, `step()`, and `endInput()`. Methods can return errors. `step()` returns `ex.pipe.Step(Output)` with `.output`, `.need_input`, or `.done`. `.need_input` ends the current input borrow. After `endInput()`, the cursor may emit tail outputs before returning `.done`. An optional `wantsInput()` can stop the first read when the cursor already has enough input. |
| Sink | Implements `push(output)` as a sender with empty success values and `finish()` as a sender with the pipeline's success values. The output can be borrowed through push and its cleanup. Finish is called after tail output has drained. Its success values must survive cleanup of the finish sender. Take a resource ticket inside the sink and return an independent value. |

`ex.source.fromPull(producer)` (or passing a stateful producer declaring `pull()` directly to `ex.pipeline`) adapts a producer whose `pull()` returns a sender with one optional value. A null optional means EOF. The producer can use `commitItem()` to mark an item consumed before push, `retire()` to return a release sender after delivery, `earlyEnd()` to track interruption of delivery, and `finish()` to release its reading state on every terminal path. A borrowed item must remain valid after read cleanup through delivery and release.

## Queue work between pipelines

For a bounded handoff between two pipelines, use a channel reader and writer. The writer closes the channel at normal EOF. The default `writer()` accepts independent values or transferable handles. Use `borrowedWriter()` when the caller can keep the backing storage valid through downstream delivery and cleanup. A value type with `pub const channel_owned = true` supplies `take(*T) T` and `deinit(*T)`. Its writer accepts a movable `*T` handle and transfers ownership at admission. Its reader delivers a mutable handle that it releases after delivery cleanup. Use `ex.sync.channel(T, .{ .capacity = capacity })` chained with `.letValue(...)` to allocate a channel at start, deliver a borrowed `ChannelView(T)` downstream, and drain and destroy the channel during cleanup. Chain `.retire()` to release it before subsequent stages. See the [queued echo example](../examples/async_echo.zig).

## Moving an item into a channel

Use `ex.pipeline(source, transform, sink)` or its alias `ex.sender`. POSIX pipe operations are also available under `ex.io.pipe`.

For an `OwnedMessage` or `BufferLease`, call `channel.sendOwned(&item)` or `channel.writer().push(&item)`. Keep the original handle at a stable address until completion. Successful admission empties it, including direct delivery to a waiting reader. Cancellation before admission and `ChannelClosed` leave it intact. Both senders are one-shot. With an explicit `receive()`, release the returned handle or move it again. A channel reader in a pipeline performs that release automatically.

```zig
var lease = try pool.dupe("hello");
defer lease.release();
_ = (try channel.sendOwned(&lease).syncWait(.{})) orelse return error.Canceled;
var item = (try channel.receive().syncWait(.{})).?[0].?;
defer item.release();
```

This example uses a live `Channel(ex.net.BufferLease)` with space for one item and a single consumer. See [ownership tests](../tests/ownership.zig) for canceled, failed, and successful deliveries.
