# io_uring 后端

[English](io_uring.md) · **简体中文** · [文档目录](README.zh-CN.md)

应用代码从[网络指南](networking.zh-CN.md)或[文件指南](files.zh-CN.md)开始。本页说明 context 配置和后端对 operation 的保证。

## 创建 context

```zig
const ctx = try ex.IoUring.init(std.heap.page_allocator, .{
    .entries = 64,
    .completion_entries = 256,
});
defer ctx.deinit();
const Io = ex.io.For(*ex.IoUring);
```

一个 context 拥有一个 reactor 线程。 `entries` 是提交队列大小，至少为 2 且须是 2 的幂。可选的 `completion_entries` 也是 2 的幂，且不得小于 `entries`。省略时，由内核决定完成队列大小。内核还可能施加其他限制。内核队列容量通过上述选项配置，会话并发上限则按需用 `ex.sync.Semaphore` 控制。

Context 优先使用内核支持的延迟任务执行。内核拒绝这些初始化选项时，可以回退到普通 ring。初始化要求 `IORING_FEAT_NODROP` 并探测批量取消能力，后者由 Linux 5.19 引入。提供缓冲区与 multishot 的支持条件单独检查。

## 选择调度位置

| API | 返回类型 | 执行位置 |
|---|---|---|
| `ctx.getScheduler().schedule()` | `IoUring.Scheduler.Schedule` | Reactor 的任务队列 |
| `ctx.getScheduler().scheduleNop()` | `IoUring.Scheduler.ScheduleNop` | 内核 NOP 与对应 CQE |
| `Io.readSome(ctx, fd, buffer, offset)` | `Io.ReadSome` | 内核 I/O 请求 |
| `sender.continuesOn(pool.getScheduler())` | `Sender.ContinuesOn(PoolScheduler)` | 在指定线程池交付完成信号 |

其他线程提交请求时会唤醒 reactor。SQ 短时填满时，请求进入后端队列等待。Reactor 消费 CQE，并在默认情况下执行 I/O 后续操作。可能长时间占用 CPU 的处理可移到其他调度器，以便 reactor 继续交付完成事件。

## 取消与关闭

停止请求可能取消队列里的请求，也可能要求内核取消在途 I/O。已提交请求的存储须保留到目标 CQE 与关联的取消 CQE 都收尾。如果 I/O 先于取消完成，仍可能收到成功结果。

在所属 reactor 上启动的普通 I/O 会优先使用[本地取消登记](../src/backends/io_uring/cancellation.zig)。停止源首次被观察时记住所属 reactor 的编号。之后的请求只读停止状态，在 reactor 线程上挂入本地链表，完成前从链表摘除。明文连接的普通收发可以同时观察父令牌和连接关闭令牌，省去每次收发合并停止源的开销。无需给自定义 sender 添加标记。

发起停止的线程只通知对应的 reactor 重新检查令牌。通知中没有请求指针。reactor 合并通知后扫描当前登记的请求，因此一次检查的成本随活跃登记数线性增长。即使旧操作已经完成且地址被复用，检查也只会依据当前操作的令牌发起取消。显式注册的 `StopCallback` 仍同步执行。令牌来自其他 reactor 已绑定的停止源，或请求从其他线程提交时，仍使用取消槽或回调。TLS 继续通过资源守卫合并停止源。

描述符、地址与缓冲区在完成前须有效。资源视图可通过[所有权与借用规则](lifetimes.zh-CN.md)协调生命周期。使用裸 fd 时，由调用方等在途工作收尾再关闭 fd。

`ctx.shutdown()` 拒绝新工作，并请求取消队列里和在途的 I/O。关闭前接纳的 reactor 任务仍可运行。 `ctx.deinit()` 等待 reactor 退出并释放 ring，应在 reactor 外部、相关使用者收尾后调用。

## 使用提供缓冲区接收

TCP 服务可通过 `.provided_buffers = .{ .group = 1, .count = 512 }` 请求由服务管理的缓冲池。自行提供池时，要在所属 reactor 注册，并保持到源 sender 完成。每个缓冲区借用到对应交付及清理完成。即使 handler 在其他调度器完成，缓冲区也由 reactor 归还。

[RecvLoop.run](../src/backends/io_uring/recv_loop.zig) 用 `letValue` 把借用的切片传给 `handler.onBytes`。处理器返回的 sender 产出 `false` 时继续接收，产出 `true` 时提前结束。`repeatUntil` 跨轮复用已连接的[接收操作](../src/backends/io_uring/recv_buffer.zig)。处理器在清理期间仍可读取切片。提前退出时，`retire` 会等在途接收收尾、缓冲区归还后再向下游交付结果。

成功 CQE 带有 `F_MORE` 时，同一个 multishot SQE 可以交付多次接收。当前请求结束后，后端可以提交新的接收。池耗尽时可使用私有降级缓冲，数量由 `private_buffer_limit` 限制。该预算与 CQ 容量可以分别调整，参见 [CQ 容量对照](../benchmarks/results/2026-12-06-recv-sequence.md)。

## 排查与测试

- 初始化返回 `InvalidRingSize` 或 `InvalidCompletionQueueSize` 时，先检查两个队列容量。
- `SystemOutdated` 表示缺少后端所需能力。容器或沙箱禁止 io_uring 时，也可能看到权限错误。
- 新提交得到 `ContextClosed` 时，context 正在关闭。让 context 覆盖其服务的整个生命周期。
- 内核集成测试运行 `zig build test-io`。回环 echo 与缓冲耗尽测试运行 `zig build test-echo test-echo-multishot`，还需要 Python 3。

参见 [context 实现](../src/backends/io_uring/context.zig)和[内核集成测试](../tests/io_uring.zig)。
