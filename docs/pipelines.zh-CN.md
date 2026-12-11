# 数据流水线

[English](pipelines.md) · **简体中文** · [文档首页](README.zh-CN.md)

`ex.sender(source, pipe, sink)` 构造普通 sender。构造和连接均不启动 I/O。每次执行持有独立的 source、pipe 游标和 sink 状态，最终由 sink 决定整次执行的成功值。

```zig
const input = ex.source.fromSlice(u32, &.{ 1, 2, 3, 4, 5, 6 });
const first_five = ex.pipe.chain(ex.pipe.take(5), ex.pipe.chunk(3));
const batches = try ex.sender(input, first_five, ex.sink.count()).syncWait(.{});
// 成功值为 .{2}，依次交付一个三项批次和一个两项尾批。
```

`ex.pipe.map(Callback, args)` 和 `ex.pipe.filter(Callback, args)` 接受同步回调（函数加捕获参数或回调结构体），回调可返回错误。`ex.pipe.chain(left, right)` 顺序组合两个游标。`chunk(n)` 在内联数组中保存至多 n 个独立值，借用的切片或指针须先转换为独立值再分批。`ex.source.pull(Callback, args)` 与 `ex.sink.push(Callback, args)` 是镜像对称的 `ex.Port` 端点（即 `ex.Port.pull` / `ex.Port.push`），均支持同步（`?T`/`!?T` 或 `void`/`!void`）或异步（`Sender`/`!Sender`）回调，包括带可变状态 `self: *@This()` 的回调结构体。`ex.sink.discard()` 消费输出后返回空成功值。

| 组件 | 契约 |
|---|---|
| Source | 声明 `Item` 和 `feed(consumer)`。逐项调用 `consumer.push(item)`，待 sender 完成并清理后，根据唯一的 `ex.source.Flow` 值 `.more` 或 `.end_input` 继续或结束。EOF 和提前成功都由 `consumer.finish()` 产生最终结果。错误和取消直接传递。源可以在读取前检查可选的 `consumer.wantsInput()`。 |
| Pipe | 声明 `State(Input)` 和 `init(Input)`。游标声明 `Output`，实现 `accept(input)`、`step()` 和 `endInput()`，这些同步方法可以返回错误。`step()` 返回 `ex.pipe.Step(Output)`，区分 `.output`、`.need_input` 和 `.done`。`.need_input` 结束当前输入的借用。`endInput()` 后可输出尾项，然后返回 `.done`。游标已有足够输入时，可以用可选的 `wantsInput()` 跳过首次读取。 |
| Sink | `push(output)` 返回空成功值的 sender，并可借用输出直至清理完成。尾项全部交付后调用 `finish()`，其 sender 产生整个管道的成功值。成功值在收尾 sender 清理后仍须有效。若接收到资源 Ticket，应在 sink 内取走资源并返回独立值。 |

`ex.source.fromPull(producer)`（或直接把声明了 `pull()` 的有状态 producer 传给 `ex.sender`）适配已有单次读取操作。`pull()` 返回只含一个可选值的 sender，`null` 表示 EOF。producer 可用 `commitItem()` 在交付前标记该项已消费，用 `retire()` 返回交付后的释放 sender，用 `earlyEnd()` 记录交付中断，并用 `finish()` 在所有终止路径释放读取状态。借用项在读取清理之后仍须有效，直到交付与释放结束。

两个管道之间可用 channel 作有界交接。正常 EOF 时，writer 关闭 channel。默认的 `writer()` 接受独立值或可移交的句柄。若调用者能保证底层存储一直有效到下游交付和清理完成，可显式使用 `borrowedWriter()`。带 `pub const channel_owned = true` 的元素类型实现 `take(*T) T` 和 `deinit(*T)`。writer 接受可移交的 `*T`，只有入队成功才取走拥有权。reader 交付同样的句柄，并在交付清理后释放。用 `ex.sync.channel(T, .{ .capacity = capacity })` 配合 `.letValue(...)` 在启动时创建 channel 并将借用的 `ChannelView(T)` 交给下游，在清理时自动排空并销毁 channel；需要提前回收时接 `.retire()`。参见[排队回显示例](../examples/async_echo.zig)。
