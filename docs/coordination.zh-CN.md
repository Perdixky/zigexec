# 定时器、队列与许可

[English](coordination.md) · **简体中文** · [文档目录](README.zh-CN.md)

想限制等待时间，用截止时间。想限制排队数量，用通道。想限制同时占用资源的任务数，用信号量。

## 截止时间

用 `.withTimeout(ctx, ns)`（或 `time.withTimeout`）为 sender 设置相对超时。示例从已打开的流中读取消息到 16 字节缓冲区，从启动起最多等待两秒。

```zig
const Stream = @TypeOf(connection);
const Read = Stream.Receive.WithTimeout(*ex.IoUring);
var buffer: [16]u8 = undefined;
const read: Read = connection.receive(&buffer, .{}).withTimeout(ctx, 2 * std.time.ns_per_s);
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

`time.ticks(ctx, period_ns)` 创建 `time.Ticks(Context)` 数据源。用 `ex.pipeline(ticks, ex.pipe.identity(), ex.sink.push(Handle, args))` 逐项处理，或用 `ex.pipe.take(n)` 在第 n 个 tick 后成功结束。每个条目含计划时间和错过的周期数，慢 handler 完成后沿固定时间线继续。

## 限制队列与资源数量

用分配器和正容量创建 `sync.Channel(T)`。队列满时发送方等待，队列打开且为空时接收方等待。发送和接收都是可组合的 sender，支持取消。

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

通道关闭后拒绝新发送，已有值仍可读完。 `receive` 成功元组里的 optional 表示值或已排空。 `syncWait` 的外层 optional 表示成功或停止。销毁前先等所有等待者收尾，并排空通道。

用 `sync.Semaphore.init(available, maximum)` 管理许可。做作用域限流或并发上限时优先用 `acquirePermit()`：它按 FIFO 排队并产出一次性 `PermitTicket`（`borrowed_result = true`），若未调用 `ticket.take()` 转移所有权，许可会在 operation 清理时（无论成功、报错还是取消）自动归还；需要移交给子任务时调用 `ticket.take()` 取出 `Permit`，再用 `permit.hold()` 绑定到子任务清理阶段自动归还。单纯的事件门通知（如 `init(0, 1)`）可使用 `acquire()` 与 `release()`。取消会摘除等待节点。

## 限制阻塞任务

`io.Worker.init(allocator, threads, capacity)` 的容量包括执行中和排队中的任务。目录枚举和域名解析都接收 worker。队列满时返回 `WorkerQueueFull`。取消可以阻止排队任务启动，目录操作要等正在执行的调用返回。DNS 任务可以提前报告取消，由 worker 回收迟到的结果。让 worker 存活到相关任务收尾，再调用 `deinit`。
