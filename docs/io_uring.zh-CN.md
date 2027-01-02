# io_uring 驱动

[English](io_uring.md) · **简体中文** · [文档目录](README.zh-CN.md)

应用代码从[网络指南](networking.zh-CN.md)或[文件指南](files.zh-CN.md)开始。本页说明 context 配置和驱动对 operation 的保证。

## 创建 context

```zig
const ctx = try ex.IoUring.init(std.heap.page_allocator, .{
    .entries = 64,
    .completion_entries = 256,
});
defer ctx.deinit();
const Io = ex.io.For(*ex.IoUring);
```

创建 context 的线程负责驱动 ring。`init` 不创建额外线程。在这个线程上调用 `sender.syncWait(env)`，其内部的 `RunLoop` 会推进该线程拥有的所有 ring。

`entries` 是提交队列大小，至少为 2 且须是 2 的幂。可选的 `completion_entries` 也是 2 的幂，且不得小于 `entries`。省略时，由内核决定完成队列大小。内核还可能施加其他限制。内核队列容量通过上述选项配置，会话并发上限则按需用 `ex.sync.Semaphore` 控制。

Context 优先使用内核支持的延迟任务执行。内核拒绝这些初始化选项时，可以回退到普通 ring。初始化要求 `IORING_FEAT_NODROP` 并探测批量取消能力，后者由 Linux 5.19 引入。提供缓冲区与 multishot 的支持条件单独检查。

### 注册套接字

`fixed_files` 默认为 0。配置正数时，驱动在 ring 中建立对应容量的固定文件表，建表失败会从 `init` 返回错误。流式监听套接字可以在多次接入之间复用一个槽。每条明文 `ByteStream` 连接还可用一个槽执行收发，包括 multishot 接收。表满或单个套接字注册失败时，该套接字沿用普通 fd。底层裸 fd 操作、TLS 数据传输以及数据报继续使用普通 fd。

容量按共享 ring 的监听套接字和长连接数量估算。一个监听套接字加 32 条连接可以设置 `.fixed_files = 33`。注册与移除各需一次系统调用，短连接可能得不偿失。文件表持有套接字引用，缓冲区独立管理。销毁 context 前先关闭或丢弃已注册的所有者。即使进程已复用旧 fd 编号，驱动也会等原来的 I/O 和取消操作结束后再归还槽。

## 驱动事件循环

```zig
const Jobs = struct {
    fn start(context: *ex.IoUring, scope: ex.AsyncScopeToken) !void {
        try scope.spawn(ex.io.sleepFor(context, std.time.ns_per_ms));
        try scope.spawn(context.getScheduler().scheduleNop());
    }
};
_ = try ex.just(.{}).letAsyncScope(Jobs.start, .{ctx})
    .syncWait(.{ .allocator = std.heap.page_allocator });
```

最外层的 `syncWait` 驱动 I/O，[异步作用域](scopes.zh-CN.md)负责等待子任务和清理。显式作用域可用 `scope.join().syncWait(env)`。手动连接并调用 `start()` 时，在创建线程上运行 `loop.run()`，由接收者在收尾后调用 `loop.finish()`。单独调用 `start()` 只启动操作。若创建线程在普通条件变量或 `Thread.join()` 上阻塞，等待中的 I/O 就无法继续交付。

## 选择调度位置

| API | 返回类型 | 执行位置 |
|---|---|---|
| `ctx.getScheduler().schedule()` | `IoUring.Scheduler.Schedule` | Reactor 的任务队列 |
| `ctx.getScheduler().scheduleNop()` | `IoUring.Scheduler.ScheduleNop` | 内核 NOP 与对应 CQE |
| `Io.readSome(ctx, fd, buffer, offset)` | `Io.ReadSome` | 内核 I/O 请求 |
| `sender.continuesOn(pool.getScheduler())` | `Sender.ContinuesOn(PoolScheduler)` | 在指定线程池交付完成信号 |

创建线程可以直接填写 SQE，事件循环批量提交。SQ 填满时，后续请求排队。其他线程通过收件队列提交，并按需唤醒创建线程。`readSome`、`recv`、`scheduleNop` 等单次请求成功时在创建线程交付。`ex.getCompletionScheduler(sender)` 可取得这个调度器，`sender.onWith(pool.getScheduler(), expression)` 会在计算结束后调度回来。`affine()` 则返回环境中的启动调度器，默认由 `syncWait` 提供。参数错误或启动前取消可能在提交线程直接交付。

## 线程与 CPU 局部性

创建 ring 的线程负责驱动它。[Linux 为线程选择 CPU](https://codebrowser.dev/linux/linux/kernel/sched/fair.c.html#8519)，负载变化时可以迁移线程。zigexec 保留线程原有的 CPU 允许范围。

[线程池](../src/schedulers/thread_pool.zig)的工作线程向自己的池提交任务时，优先放进本地队列，空闲线程可以窃取任务。来自池外的提交进入共享队列。因此，`affine()` 返回同一个池时，执行任务的线程和 CPU 都可能变化。

## 取消与关闭

停止请求可能取消队列里的请求，也可能要求内核取消在途 I/O。已提交请求的存储须保留到目标 CQE 与关联的取消 CQE 都收尾。如果 I/O 先于取消完成，仍可能收到成功结果。

在所属 reactor 上启动的普通 I/O 会优先使用[本地取消登记](../src/backends/io_uring/cancellation.zig)。停止源首次被观察时记住所属 reactor 的编号。之后的请求只读停止状态，在 reactor 线程上挂入本地链表，完成前从链表摘除。明文连接的普通收发可以同时观察父令牌和连接关闭令牌，省去每次收发合并停止源的开销。无需给自定义 sender 添加标记。

发起停止的线程只通知对应的 reactor 重新检查令牌。通知中没有请求指针。reactor 合并通知后扫描当前登记的请求，因此一次检查的成本随活跃登记数线性增长。即使旧操作已经完成且地址被复用，检查也只会依据当前操作的令牌发起取消。显式注册的 `StopCallback` 仍同步执行。令牌来自其他 reactor 已绑定的停止源，或请求从其他线程提交时，仍使用取消槽或回调。TLS 继续通过资源守卫合并停止源。

描述符、地址与缓冲区在完成前须有效。资源视图可通过[所有权与借用规则](lifetimes.zh-CN.md)协调生命周期。使用裸 fd 时，由调用方等在途工作收尾再关闭 fd。

`ctx.shutdown()` 可从任意线程调用，它拒绝新工作，并请求取消队列里和在途的 I/O。关闭前接纳的 reactor 任务仍可运行。等所有使用者收尾后，在创建线程上、该 context 的回调之外调用 `ctx.deinit()`，排空剩余工作并释放 ring。

## 使用提供缓冲区接收

明文 TCP 可用 `preferReceivePool` 选择在所属 reactor 注册的缓冲池。保持池有效，直到接收链完成清理。高层 `receive(.{})` 交付独立拥有的帧或 EOF。来自内核提供缓冲区的帧会复制到自有存储，读端可以继续解析同一缓冲区中的后续帧。

[RecvLoop.run](../src/backends/io_uring/recv_loop.zig) 用 `letValue` 把借用的切片传给 `handler.onBytes`。处理器返回的 sender 产出 `false` 时继续接收，产出 `true` 时提前结束。`repeatUntil` 跨轮复用已连接的[接收操作](../src/backends/io_uring/recv_buffer.zig)。处理器在清理期间仍可读取切片。提前退出时，`retire` 会等在途接收收尾、缓冲区归还后再向下游交付结果。

成功 CQE 带有 `F_MORE` 时，同一个 multishot SQE 可以交付多次接收。当前请求结束后，驱动可以提交新的接收。池耗尽时可使用私有降级缓冲，数量由 `private_buffer_limit` 限制。该预算与 CQ 容量可以分别调整，参见 [CQ 容量对照](../benchmarks/results/2026-12-06-recv-sequence.md)。

## 排查与测试

- 初始化返回 `InvalidRingSize` 或 `InvalidCompletionQueueSize` 时，先检查两个队列容量。
- `SystemOutdated` 表示缺少驱动所需能力。容器或沙箱禁止 io_uring 时，也可能看到权限错误。
- 新提交得到 `ContextClosed` 时，context 正在关闭。让 context 覆盖其服务的整个生命周期。
- 内核集成测试运行 `zig build test-io`。回环 echo 与缓冲耗尽测试运行 `zig build test-echo test-echo-multishot`，还需要 Python 3。

参见 [context 实现](../src/backends/io_uring/context.zig)和[内核集成测试](../tests/io_uring.zig)。
