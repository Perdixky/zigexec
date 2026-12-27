# 定时器、队列与许可

[English](coordination.md) · **简体中文** · [文档目录](README.zh-CN.md)

想限制等待时间，用截止时间。想限制排队数量，用通道。想限制同时占用资源的任务数，用信号量。

## 截止时间

用 `.withTimeout(ctx, ns)`（或 `time.withTimeout`）为 sender 设置相对超时。示例从已打开的流中读取消息到 16 字节缓冲区，从启动起最多等待两秒。

```zig
const Stream = @TypeOf(connection);
const Read = Stream.ReceiveInto.WithTimeout(*ex.IoUring);
var buffer: [16]u8 = undefined;
const read: Read = connection.receiveInto(&buffer, .{}).withTimeout(ctx, 2 * std.time.ns_per_s);
const result = (try read.syncWait(.{})) orelse return;
switch (result[0]) {
    .message, .fragment => |msg| std.debug.print("read {d} bytes\n", .{msg.payload.len}),
    .eof => {},
}
```

多个步骤共用截止时间时，先通过 `time.Instant.now().add(duration_ns)` 计算一次，再传给 `time.withDeadline`。时间点基于单调时钟。 `sleepFor(ctx, ns)` 等待一段时长，`sleepUntil(ctx, deadline)` 等待指定时间点。

| 结果 | 含义 |
|---|---|
| 成功元组 | 目标任务以成功值赢得竞速。 |
| `error.TimedOut` | 截止时间赢得竞速，或在启动前已经过期。 |
| Stopped | 任务停止，例如父级 stop token 赢得竞速。 |
| 其他错误 | 目标任务或定时器出错。 |

截止时间包装器等两侧都收尾后才完成。阻塞系统调用可能延迟收尾。借用的缓冲区须保持有效到完成。I/O 超时或停止前可能已经传输了部分 payload。

## 周期 tick

把 `var timer = ex.time.timer(ctx, period_ns)` 保存在稳定地址。`timer.next()` 返回发送一个 `Tick` 的 sender，包含计划时间与错过的周期数。用 `timer.next().then(handle, .{}).repeatUntil()` 逐次等待，`handle` 返回 true 时结束。处理较慢时仍按原计划推进。

## 限制队列与资源数量

`sync.Channel(T)` 和 `sync.channel(T, options)` 是 zigexec 提供的有界 FIFO。后者返回管理队列生命周期的 sender。两者共用[一份实现](../src/sync/channel.zig)。C++26 的 [`<execution>`](https://eel.is/c++draft/execution.syn) 没有 `async_channel`。这里采用了独立提案 P0260R23 的[非等待操作](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p0260r23.html#wording-concurrent-concept)和[异步操作](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p0260r23.html#wording-async-concept)，保留了 Zig 的错误联合和显式所有权。需要阻塞等待时可以用 `syncWait`，没有另加阻塞接口和 `emplace` 系列。

```zig
var q = try ex.sync.Channel(u32).init(allocator, 32);
defer q.deinit();

try q.tryPush(21);
_ = try q.asyncPush(42).syncWait(.{});
q.close();
const first = try q.tryPop(); // 21
const second = (try q.asyncPop().syncWait(.{})).?[0]; // 42
```

| 操作 | 成功 | 暂时不能完成 | 关闭后 |
|---|---|---|---|
| `tryPush(item)` | `void` | `ChannelFull` 或竞争错误 | `ChannelClosed` |
| `tryPop()` | `T` | `ChannelEmpty` 或竞争错误 | 读完余项后 `ChannelClosed` |
| `asyncPush(item)` | 空元组 | 等待空间 | `ChannelClosed` |
| `asyncPop()` | 一个 `T` | 等待数据 | 读完余项后 `ChannelClosed` |

把 `q.producer()` 传给写入任务，把 `q.consumer()` 传给读取任务。生产端提供 `tryPush`、`asyncPush`、`send`、`sendOwned`，消费端提供 `tryPop`、`asyncPop`、`receive`。两端都可以查询 `capacity()`、`isClosed()` 或显式调用 `close()` 关闭整个队列。关闭后仍可读完缓冲区。

`Channel` 和 `ChannelView` 都支持这两个端点。每个端点只借用一个指针，复制端点不会延长队列寿命。手动管理队列时，等所有任务清理完再调用 `deinit()`。使用 `sync.channel` 时，在持有视图的子链里完成所有读写。参见[回显示例](../examples/async_echo.zig)。

`try` 操作不会等待锁或执行其他等待者的回调。`ChannelBusy` 表示内部锁被占用。`ChannelBusyAsync` 表示需要唤醒异步等待者。遇到后者应转用异步操作，持续重试可能永远无法推进。`isClosed()` 只反映查询时的状态。`close()` 可重复调用，它拒绝新写入并唤醒等待者。`capacity()` 只限制队列中的元素数量。并发任务、已取出的消息和正在等候入队的消息都要单独控制。

`asyncPush` 和 `asyncPop` 交给接收方的启动调度器交付结果。`syncWait` 自动提供调度器，手动连接时须设置 `start_scheduler`。等待期间取消会收到 stopped，已确定的交接不会被迟到的取消撤销。调度器若拒绝交付则报告调度错误，已经出队的唯一句柄由框架释放。`send`、`sendOwned`、`receive` 保留原来的内联完成语义。`receive` 在关闭并排空时成功交付 `null`。当 `T` 本身可选时，`asyncPop` 可以明确区分值 `null` 和队列关闭。

普通值直接传 `item`。对 `channel_owned` 类型，使用 `tryPush(&item)` 或 `asyncPush(&item)` 并让句柄保持有效到操作完成。只有接纳时才调用 `take()`，失败的 `tryPush` 不改变句柄。自定义 `take()` 应只移交句柄，避免阻塞或重入队列。队列在初始化时分配一次环形缓冲区，等待节点嵌在操作状态中。等所有使用者退出后再 `deinit()`，它会释放剩余的唯一句柄。[队列测试](../tests/channel.zig)覆盖了取消、线程竞争、关闭和所有权。

用 `sync.Semaphore.init(available, maximum)` 管理许可。做作用域限流或并发上限时优先用 `acquirePermit()`：它按 FIFO 排队并产出一次性 `PermitTicket`（`borrowed_result = true`），若未调用 `ticket.take()` 转移所有权，许可会在 operation 清理时（无论成功、报错还是取消）自动归还；需要移交给子任务时调用 `ticket.take()` 取出 `Permit`，再用 `permit.hold()` 绑定到子任务清理阶段自动归还。单纯的事件门通知（如 `init(0, 1)`）可使用 `acquire()` 与 `release()`。取消会摘除等待节点。

## 限制阻塞任务

`io.Worker.init(allocator, threads, capacity)` 的容量包括执行中和排队中的任务。目录枚举和域名解析都接收 worker。队列满时返回 `WorkerQueueFull`。取消可以阻止排队任务启动，目录操作要等正在执行的调用返回。DNS 任务可以提前报告取消，由 worker 回收迟到的结果。让 worker 存活到相关任务收尾，再调用 `deinit`。
