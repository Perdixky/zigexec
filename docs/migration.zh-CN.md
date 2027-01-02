# 升级指南

[English](migration.md) · **简体中文** · [文档目录](README.zh-CN.md)

## 升级到 v0.4.0

**在创建 context 的线程上驱动 io_uring。** `IoUring.init` 不再启动专用线程。请在创建线程上调用 `sender.syncWait(env)`。如果手动启动操作，请在该线程上运行 [`RunLoop`](io_uring.zh-CN.md#驱动事件循环)。若该线程阻塞在条件变量或 `Thread.join()` 上，I/O 可能无法继续。请在同一线程上退出回调后调用 `ctx.deinit()`。

**设备接入点是 sender。** 已删除 `ex.io.protocol` 下的 `Backend`、`RequestOf` 和 `Cancellation`。自定义设备实现 `Values`、`Operation(R)` 和 `connectInto`，在 operation 的 `start` 中启动设备，完成时通知 receiver。参见[模拟设备](../tests/device_sender.zig)。`ex.io.Description`、`ex.io.Result` 和 `IoUring` 的 `submit`、`cancel` 只用于 Linux I/O。

`IoUring` 已移除 `IoCancellation` 和 `getIoCompletionScheduler`。用 `context.getScheduler()` 获取调度器，用 `ex.getCompletionScheduler(sender)` 查询支持该属性的 sender。传入 `*ex.IoUring` 的链式超时调用保持不变。若测试替身用到 `work.withTimeout` 或 `work.withDeadline`，请在替身上提供对应方法，后者还需要 `Instant` 类型。参见[测试示例](../tests/io.zig)。

**协议和执行工具改为按子模块导入。** `ex.protocol` 和 `ex.execution` 只导出子模块。原有的扁平访问路径已删除。算法入口如 `ex.just` 和 `ex.whenAll` 保持不变。可在使用处引入短名。

```zig
const ex = @import("zigexec");
const behavior = ex.protocol.completion_behavior;
const Env = ex.protocol.environment.Env;
const OperationOf = ex.protocol.operation.OperationOf;
const Receiver = ex.execution.receiver.Receiver;
const connect = ex.execution.connect;
const cleanup = ex.execution.cleanup;
```

手动连接时使用 `connect.Connection(S, R)`、`connect.connectInto(&op, &sender, receiver)` 和 `connect.start(&op)`。最后调用 `cleanup.cleanupOperation(&op)`。自定义 sender 可用 `ex.execution.sender.asSender` 添加链式接口。协议查询如 `ex.protocol.callback.CallResult` 也按子模块访问。通用类型计算仍在 `ex.meta`。参见[子模块索引](reference.zh-CN.md#自定义类型的协议)。

删除 `can_clone`、`needs_discard` 和 `forwards_value_scheduler`。直接提供适用的 `clone`、`discard` 或 `getCompletionScheduler` 方法。条件实现可写成 `pub const clone = if (allowed) copy else null;`。只有 `owned_value` 标记的类型需要提供 `move(*T) T` 或 `deinit(*T) void`。移除依赖生产者生命周期的标记。结果必须在生产者清理后仍有效。`channel_owned` 继续表示允许跨通道移交。

**完成行为已迁入 `ex.protocol.completion_behavior`。** 在 sender 的 `pub const CompletionBehavior = struct { ... };` 中声明 `timing`、`affinity` 和 `topology`。固定保证用公开常量，依赖环境的保证用同名函数，例如 `pub fn timing(comptime E: type) behavior.Timing`。旧的顶层声明不再参与查询。可用上面的 `behavior` 访问枚举和查询，例如 `behavior.timing(S, E)` 和 `behavior.isInline(S, E)`。参见[完成属性](lifetimes.zh-CN.md#完成时机亲和性与拓扑)。

公共声明可以由 `value`、`err`、`stopped` 分别覆盖。用 `behavior.ChannelOf(S, E, .err)` 查询单个通道。将旧的 `InlineCompletion` 替换为显式声明的 `timing = .synchronous` 和 `affinity = .same_thread`。

**启动调度器保留具体类型。** 通常可以直接传入 `.{ .start_scheduler = scheduler }`。在泛型 operation 中，用 `ex.protocol.environment.StartSchedulerOf(ex.protocol.receiver.EnvOf(R))` 推导启动调度器类型，避免写死 `ex.StartScheduler.Schedule`。判断停止能力时检查 `@FieldType(E, "stop_token")`，因为多个环境类型都可能使用 `NeverStopToken`。

**Operation 钩子有不兼容变更。** 将 `deinitAsync(after)` 和 `cleanup(after)` 改为 `deinit()`，将 `reset(after)` 改为 `reset()`。两个钩子都只接收可变的 self 指针，返回 `void` 或成功交付空元组的 sender。删除手动恢复回调，在 sender 内处理错误和停止。删除旧的生命周期标志，无需执行的钩子直接省略。用 `ex.protocol.operation.hasReset(Op)` 和 `ex.protocol.operation.hasDeinit(Op)` 判断是否有对应工作，用 `cleanup.ResetResult(Op)`、`cleanup.DeinitResult(Op)` 与 `void` 的比较判断是否需要驱动 sender。泛型代码可以调用 `cleanup.cleanupOperation(&op)`，即使没有可调用的 `op.deinit()` 也成立。参见[生命周期 sender](lifetimes.zh-CN.md#生命周期-sender)。

手动清理的 `cleanup.cleanupOperation` 与 `cleanup.cleanupOperations` 也只接收操作参数，返回 `void` 或 sender。删除旧的回调参数和节点中的清理存储字段。多步清理直接调用 `cleanup.cleanupOperations(.{ &a, &b })`。若返回 sender，可通过 `.then(...)` 接续或在允许阻塞时调用 `.syncWait(.{})`。

**自定义组合器需要显式转发生命周期钩子。** 删除原来的子操作字段名列表。在 `reset()` 中调用 `cleanup.resetOperation` 或 `cleanup.resetOperations`，在 `deinit()` 中调用 `cleanup.cleanupOperation` 或 `cleanup.cleanupOperations`。漏掉转发会使子操作跳过相应步骤。参见[组合子操作](lifetimes.zh-CN.md#组合子操作)。

## 升级到 v0.3.0

使用 [`.zigversion`](../.zigversion) 指定的 Zig 0.18 开发版和 LLVM 后端。原有的 source、sink 和 pipe 流水线接口已移除。用 `sequence` 或 `sequenceLast` 顺序运行固定步骤，用 `repeatUntil` 循环。并发组合 `whenAll` 和 `whenAllWithVariant` 至少需要两个输入，单个任务可直接运行。

| 需求 | 新写法 |
|---|---|
| 反复取下一项 | `receive()` 或 `next()` 接 `then(...).repeatUntil()` |
| 动态启动子任务 | `letAsyncScope` 与 `token.spawn(work)` |
| 限制待处理的数量 | `sync.Channel(T)` 的 `send`、`sendOwned` 和 `receive` |
| 连续收帧 | `stream.receive(options).letValue(handler, args).repeatUntil()` |
| 枚举目录或等待下次定时 | 把目录游标或定时器保存在稳定地址，再调用 `next()` |
| 打开操作系统管道 | `ex.io.pipe.open` |

传入调用方缓冲区时用 `stream.receiveInto(&buffer, options)`。使用 `stream.receive(options)` 时，回调直接接收 `Stream.OwnedReceive`。原有的 `use` 和 `Use` 已移除。同步消费改用 `then`，异步处理改用 `letValue`，并[显式安排释放](lifetimes.zh-CN.md#io-资源交接)。许可、待握手套接字和队列分别直接接收 `Permit`、`Pending` 和 `Channel(T)`。

把 `OwnedMessage.initFromPool(&pool, frame)` 改为 `OwnedMessage.init(pool.allocator(), frame)`，把 `BufferLease.dupePool(&pool, bytes)` 改为 `BufferLease.dupeAllocator(pool.allocator(), bytes)`。池化租约现在使用 `BufferLease.Source` 的 `.allocator` 分支。池的底层分配器字段改名为 `backing_allocator`。所有使用者释放存储后才能销毁[缓冲池](networking.zh-CN.md#选择缓冲区策略)。

### 自定义 receiver 和 sender

使用 `ex.execution.connect.connectInto(&operation, &sender, &receiver)` 转移可变 sender 的所有权。交付结果后，接收方可能立即销毁 operation，因此须在调用 `setValue` 或 `setStopped` 前完成清理，之后不要再访问 `self`。

将成功和失败处理合并到 `pub fn setValue(self: *Self, result: Errors!Values) void` 中，用 `result catch |err|` 处理失败，保留 `setStopped()`。

发送端用 `self.receiver.setValue(.{value})` 按值交付成功元组，用 `self.receiver.setValue(err)` 交付错误。移除元组指针参数，以及只用于保持元组地址稳定的字段。中间层直接转发 `result`。从清理时仍会检查的源字段移交资源时，在生产者一侧调用 `ex.execution.ownership.moveValue(&self.output)`。

删除原有的错误能力和一次性执行标记。普通作用域的 `spawn` 在实际交付处检查错误集，仍可能失败的任务需要先用 `uponError` 或 `letError` 恢复。见[自定义 receiver 示例](lifetimes.zh-CN.md#operation-的稳定地址)。

`repeat()` 和 `repeatUntil()` 复用已连接的 operation，即使它实现了清理钩子。需要在各轮之间执行的工作应移到 [`reset`](lifetimes.zh-CN.md#在-repeat-中复用-operation)。

## 升级到 0.2

先检查跨队列传递的值，以及回调结束后还要使用的值。0.2 会在编译期检查更多所有权约束，包括嵌在其他类型里的唯一句柄。

### 选择发送方式

| 传入队列的值 | 调用 | 谁负责释放 |
|---|---|---|
| `u32` 等独立值 | `channel.send(value)` | 无需释放。 |
| `BufferLease` 或 `OwnedMessage` | `channel.sendOwned(&item)` | 成功接纳后由接收方负责，失败则仍由调用方负责。 |

队列满时，发送操作需要等待。完成前请保持原句柄地址稳定。若在接纳前取消，句柄仍然有效。

### 检查结果的生命周期

- **共享**　在 `split` 之前消费唯一结果。克隆关联的 sender 前检查 `ex.protocol.sender.isCloneable(S)`。
- **重复**　每次移交都要创建新的 sender。`sendOwned` 只能运行一次。
- **放弃任务**　对尚未连接的 sender 调用一次 `ex.execution.cleanup.discardSender(&sender)`。连接后即使没有启动，也要清理 operation。

竞速落败、停止请求和 future 的处理方式见[成功值的唯一所有权](lifetimes.zh-CN.md#成功值的唯一所有权)。

推荐通过 `preferReceivePool` 设置接收缓冲池。接收缓冲池和[排队回显](networking.zh-CN.md#选择缓冲区策略)使用的消息池彼此独立。运行 `zig build test-all`，并覆盖接纳前取消和成功移交后清理两种情形。
