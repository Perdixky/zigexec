# 定时器、队列与许可

[English](coordination.md) · **简体中文** · [文档目录](README.zh-CN.md)

## 截止时间

用 `time.withTimeout` 为 sender 设置相对超时。示例从已打开的流中精确读取 16 字节，从启动起最多等待两秒。

```zig
const Stream = @TypeOf(connection);
const Read = ex.time.WithTimeout(*ex.IoUring, Stream.Receive);
var buffer: [16]u8 = undefined;
var slot: Stream.Slot = .{ .storage = &buffer };
const read: Read = ex.time.withTimeout(ctx, connection.receive(&slot, .{}), 2 * std.time.ns_per_s);
const result = (try read.syncWait(.{})) orelse return;
if (result[0] != .eof) std.debug.print("read {d} bytes\n", .{slot.message.payload.len});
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

`time.ticks(ctx, period_ns)` 返回 `time.Ticks(Context)` 序列，可用 `seq.transformEach` 为每一项组合 sender，再用 `seq.ignoreAllValues` 等待序列结束。每个条目包含计划的 `Instant` 与错过的周期数。调度沿固定时间线推进，慢 handler 会收到错过的周期数，并从下一周期继续处理。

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

用 `sync.Semaphore.init(available, maximum)` 管理许可。许可用尽时，`acquire()` 返回的 `sync.Semaphore.Acquire` sender 按 FIFO 排队。成功取得许可后，用 `release()` 归还。取消会摘除等待节点。

## 限制阻塞任务

`io.Worker.init(allocator, threads, capacity)` 的容量包括执行中和排队中的任务。目录枚举和域名解析都接收 worker。队列满时返回 `WorkerQueueFull`。取消可以阻止排队任务启动，目录操作要等正在执行的调用返回。DNS 任务可以提前报告取消，由 worker 回收迟到的结果。让 worker 存活到相关任务收尾，再调用 `deinit`。
