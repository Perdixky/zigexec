# 数据流水线

[English](pipelines.md) · **简体中文** · [文档首页](README.zh-CN.md)

`ex.pipeline(source, pipe, sink)` 构造普通 sender。构造和连接均不启动 I/O。每次执行持有独立的 source、pipe 游标和 sink 状态，最终由 sink 决定整次执行的成功值。

```zig
const input = ex.source.fromSlice(u32, &.{ 1, 2, 3, 4, 5, 6 });
const first_five = ex.pipe.take(5).chunk(3);
const batches = try ex.pipeline(input, first_five, ex.sink.count()).syncWait(.{});
// 成功值为 .{2}，依次交付一个三项批次和一个两项尾批。
```

## 跟踪这六个输入

| 阶段 | 输出 |
|---|---|
| `fromSlice` | 依次提供 1 到 6。 |
| `take(5)` | 取前五项，剩下的 6 不进入分批阶段。 |
| `chunk(3)` | 先交付 `[1, 2, 3]`，输入结束后再交付 `[4, 5]`。 |
| `count()` | 数的是批次，结果为 `2`。 |

`through`、`map`、`filter`、`take` 和 `chunk` 可以直接串联，按从左到右的顺序执行。`take(5).chunk(3)` 取前五项再分批，`chunk(3).take(5)` 则先分批再取前五批。需要显式声明类型时，`first_five` 的类型写作 `ex.pipe.Take.Chunk(3)`。

`map` 和 `filter` 支持会返回错误的同步回调。`chunk(n)` 内联保存至多 n 个独立值，借用的切片或指针要先转换为独立值。无需结果时可用 `ex.sink.discard()`。

## 用 `through` 逐项变换

`through` 和 `then` 一样，第一个参数传函数或结构体类型，第二个参数传捕获值。沿用组合指南中的[函数 `time` 和结构体类型 `Time`](combinators.zh-CN.md#函数与回调结构体)，下面两种写法都会把前五项乘以 `2` 再分批。

```zig
const by_fn = ex.pipe.take(5).through(time, .{2}).chunk(3);
const by_type = ex.pipe.take(5).through(Time, .{2}).chunk(3);
```

对于上面的六个输入，两种写法都依次交付 `[2, 4, 6]` 和 `[8, 10]`。`through` 和 `map` 一样逐项同步调用回调，返回值可以是 `U` 或 `!U`。

## 实现自定义组件

如果一个输入可以产生多项输出，可传入实现 `State` 和 `init` 的自定义类型及其初始状态。`ex.pipe.through(Decode, .{}).take(5)` 取解码后的前五项，`ex.pipe.take(5).through(Decode, .{})` 则只把前五项输入交给解码器。

`ex.source.pull` 与 `ex.sink.push` 分别对应 `ex.Port.pull` 和 `ex.Port.push`。同步回调返回 `?T`、`!?T` 或 `void`、`!void`，异步回调返回 `Sender` 或 `!Sender`。两者都支持带捕获参数的函数和接收 `self: *@This()` 的有状态回调。

| 组件 | 契约 |
|---|---|
| Source | 声明 `Item` 和 `feed(consumer)`。逐项调用 `consumer.push(item)`，待 sender 完成并清理后，根据唯一的 `ex.source.Flow` 值 `.more` 或 `.end_input` 继续或结束。EOF 和提前成功都由 `consumer.finish()` 产生最终结果。错误和取消直接传递。源可以在读取前检查可选的 `consumer.wantsInput()`。 |
| Pipe | 声明 `State(Input)` 和 `init(Input)`。游标声明 `Output`，实现 `accept(input)`、`step()` 和 `endInput()`，这些同步方法可以返回错误。`step()` 返回 `ex.pipe.Step(Output)`，区分 `.output`、`.need_input` 和 `.done`。`.need_input` 结束当前输入的借用。`endInput()` 后可输出尾项，然后返回 `.done`。游标已有足够输入时，可以用可选的 `wantsInput()` 跳过首次读取。 |
| Sink | `push(output)` 返回空成功值的 sender，并可借用输出直至清理完成。尾项全部交付后调用 `finish()`，其 sender 产生整个管道的成功值。成功值在收尾 sender 清理后仍须有效。若接收到资源 Ticket，应在 sink 内取走资源并返回独立值。 |

`ex.source.fromPull(producer)`（或直接把声明了 `pull()` 的有状态 producer 传给 `ex.sender`）适配已有单次读取操作。`pull()` 返回只含一个可选值的 sender，`null` 表示 EOF。producer 可用 `commitItem()` 在交付前标记该项已消费，用 `retire()` 返回交付后的释放 sender，用 `earlyEnd()` 记录交付中断，并用 `finish()` 在所有终止路径释放读取状态。借用项在读取清理之后仍须有效，直到交付与释放结束。

## 在流水线之间排队

两个管道之间可用 channel 作有界交接。正常 EOF 时，writer 关闭 channel。默认的 `writer()` 接受独立值或可移交的句柄。若调用者能保证底层存储一直有效到下游交付和清理完成，可显式使用 `borrowedWriter()`。带 `pub const channel_owned = true` 的元素类型实现 `take(*T) T` 和 `deinit(*T)`。writer 接受可移交的 `*T`，只有入队成功才取走拥有权。reader 交付同样的句柄，并在交付清理后释放。用 `ex.sync.channel(T, .{ .capacity = capacity })` 配合 `.letValue(...)` 在启动时创建 channel 并将借用的 `ChannelView(T)` 交给下游，在清理时自动排空并销毁 channel；需要提前回收时接 `.retire()`。参见[排队回显示例](../examples/async_echo.zig)。

## 将句柄移交给通道

流水线使用 `ex.pipeline(source, transform, sink)` 或兼容别名 `ex.sender`。POSIX 管道操作也可以从 `ex.io.pipe` 调用。

发送 `OwnedMessage` 或 `BufferLease` 时使用 `channel.sendOwned(&item)` 或 `channel.writer().push(&item)`。完成前保持句柄地址稳定。通道接纳消息后会清空原句柄，直接交给等待中的读者也一样。接纳前被取消或收到 `ChannelClosed` 时，原句柄仍然有效。两个发送入口都返回一次性 sender。直接调用 `receive()` 后需要释放或再次移交收到的句柄。流水线中的 channel reader 会在交付结束后自动释放。

```zig
var lease = try pool.dupe("hello");
defer lease.release();
_ = (try channel.sendOwned(&lease).syncWait(.{})) orelse return error.Canceled;
var item = (try channel.receive().syncWait(.{})).?[0].?;
defer item.release();
```

示例假设 `Channel(ex.net.BufferLease)` 已创建，有一个空位，且只有一个消费者。取消、失败和成功交付路径见[所有权测试](../tests/ownership.zig)。
