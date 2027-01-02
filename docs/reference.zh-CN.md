# API 索引

[English](reference.md) · **简体中文** · [文档目录](README.zh-CN.md)

示例用 `const ex = @import("zigexec");` 导入库。完整用法见指南，准确签名和类型可直接查阅源码。

## 如何分层

| 层次 | 职责 |
|---|---|
| [执行核心](../src/core.zig) | `protocol`、`execution` 定义任务如何连接、启动和完成。`then`、`whenAll`、作用域和调度器组合这些任务。`sync` 提供通道和信号量。 |
| [面向应用的 Linux 组件](../src/root.zig) | `io` 提供读写等基础 sender，`time` 提供定时和超时。`fs`、`net` 进一步封装文件、连接和消息的使用与释放。 |
| [Linux 驱动](io_uring.zh-CN.md) | `IoUring` 管理提交队列、完成队列、唤醒和取消。应用创建并持有这个 context。 |

自定义设备 sender 可以直接接入执行核心。参见[单独构建核心](getting_started.zh-CN.md#只使用执行核心)。

## 方法名和返回类型

用小驼峰方法构造 sender，用对应的大驼峰类型声明返回值或字段。

| 调用 | 返回类型 |
|---|---|
| `ex.sequence(.{ a, b })` | `ex.Sequence(.{ A, B })` |
| `ex.variantSender(choice)` | `ex.VariantSender(Choice)` |
| `ex.unlessStopRequested()` | `ex.UnlessStopRequested` |
| `stream.send(bytes, .{})` | `Stream.Send` |
| `work.letAsyncScope(run, .{})` | `Work.LetAsyncScope(run, .{})` |
| `work.on(scheduler)` | `Work.On(Scheduler)` |
| `work.onWith(scheduler, expression)` | `Work.OnWith(Scheduler, Expression)` |
| `work.unstoppable()` | `Work.Unstoppable` |
| `work.stoppedAsOptional()` | `Work.StoppedAsOptional` |
| `listener.acceptPending()` | `Listener.AcceptPending` |
| `pending.open()` | `Listener.Pending.Open` |
| `listener.accept()` | `Listener.Accept` |
| `sessions.join()` | `ex.CountingScope.Join` |
| `ex.spawnFuture(work, token, env)` | `ex.SpawnFuture(Work, Token)` |
| `file.readAt(buffer, offset)` | `File.ReadAt` |
| `scheduler.schedule()` | `Scheduler.Schedule` |
| `channel.producer()` | `Channel.Producer` |
| `channel.consumer()` | `Channel.Consumer` |
| `channel.sendOwned(&item)` | `Channel.SendOwned` |
| `channel.receive()` | `Channel.Receive` |
| `channel.asyncPush(item)` | `Channel.AsyncPush` |
| `channel.asyncPop()` | `Channel.AsyncPop` |
| `channel.tryPush(item)` | `Channel.TryPushError!void` |
| `channel.tryPop()` | `Channel.TryPopError!T` |
| `ex.io.readable(ctx, fd)` | `ex.io.Readable(Context)` |
| `pc.initiate(ctx, options)` | `Preconnection.Initiate(Context)` |
| `connection.send(message, context)` | `Connection.View.Send` |
| `connection.receive(.{})` | `Stream.Receive` |
| `connection.receiveInto(&buffer, .{})` | `Stream.ReceiveInto` |
| `work.withTimeout(ctx, ns)` | `Work.WithTimeout(Context)` |
| `work.retire()` | `Work.Retire` |

表中的 `Stream`、`Listener`、`File` 和 `Socket` 是针对具体 context 的视图类型。需要查询 sender 的实现类型时使用 `.Implementation`。`syncWait` 等消费者直接返回普通结果。

## 自定义类型的协议

用 `const protocol = ex.protocol;` 和 `const execution = ex.execution;` 分别引入[协议](../src/protocol/root.zig)和[执行工具](../src/execution/root.zig)。表中列出各子模块的成员。通用类型计算仍在 `ex.meta`。

| 子模块 | 常用成员 | 源码 |
|---|---|---|
| `protocol.sender` | `isSender`、`isCloneable`、`ValuesOf`、`ValueOf`、`WaitResult` | [sender.zig](../src/protocol/sender.zig) |
| `protocol.completion_behavior` | `ChannelOf(S, E, .err)`、`timing(S, E)`、`affinity(S, E)`、`topology(S, E)`、`CompletionBehaviorOf(S)` | [completion_behavior.zig](../src/protocol/completion_behavior.zig) · [完成属性](lifetimes.zh-CN.md#完成时机亲和性与拓扑) |
| `protocol.receiver` | `EnvOf` | [receiver.zig](../src/protocol/receiver.zig) |
| `protocol.operation` | `OperationOf`、`ChildOf`、`isOperation`、`hasReset`、`hasDeinit` | [operation.zig](../src/protocol/operation.zig) |
| `protocol.completion` | `Completion` | [completion.zig](../src/protocol/completion.zig) |
| `protocol.environment` | `Env`、`UnstoppableEnv`、`Environment`、`StartSchedulerOf` | [environment.zig](../src/protocol/environment.zig) |
| `protocol.stop_token` | `StopSource`、`StopToken`、`NeverStopToken`、`StopCallback` | [stop_token.zig](../src/protocol/stop_token.zig) |
| `protocol.callback` | `CallResult` | [callback.zig](../src/protocol/callback.zig) |
| `protocol.scope` | `isScopeToken`、`isScopeAssociation` | [scope.zig](../src/protocol/scope.zig) |
| `protocol.scheduler` | `ScheduleOf`、`hasSubmit`、`hasCompletionScheduler`、`CompletionScheduler` | [scheduler.zig](../src/protocol/scheduler.zig) |
| `protocol.ownership` | `containsOwned`、`isIndependent`、`isTransferable` | [ownership.zig](../src/protocol/ownership.zig) |
| `execution.sender` | `Sender`、`asSender` | [sender.zig](../src/execution/sender.zig) |
| `execution.receiver` | `Receiver`、`StopCallbackFor`、`connectChild` | [receiver.zig](../src/execution/receiver.zig) |
| `execution.connect` | `Connection`、`connectInto`、`start` | [connect.zig](../src/execution/connect.zig) |
| `execution.cleanup` | `onDeinit`、`cleanupOperation`、`resetOperation`、`discardSender`、`ResetResult`、`DeinitResult` | [cleanup.zig](../src/execution/cleanup.zig) |
| `execution.ownership` | `moveValue`、`discardOwned` | [ownership.zig](../src/execution/ownership.zig) |
| `execution.child_slot` | `ConnectedChild`、`DeferredChild`、`DynamicChild`、`RetiringChild` | [child_slot.zig](../src/execution/child_slot.zig) |
| `ex.io.protocol` | `JobValues`、`ReadSomeOf`、`WriteAllOf`、`OnBytesOf` | [阻塞任务和字节流](../src/io/protocol.zig) |
| `ex.net.protocol` | `Metadata`、`Decoder`、`Outgoing` | [网络协议](../src/net/protocol.zig) |

## 执行层

| 需求 | API | 指南与源码 |
|---|---|---|
| 构造完成值 | `just`、`justError`、`justStopped` | [Sender 组合](combinators.zh-CN.md) · [导出入口](../src/root.zig) |
| 按完成通道继续执行 | `then`、`letValue`、`uponError`、`letError`、`uponStopped`、`letStopped`、`stoppedAsError`、`stoppedAsOptional` | [Sender 组合](combinators.zh-CN.md) · [链式接口](../src/execution/sender.zig) |
| 顺序执行或选择分支 | `sequence`、`variantSender`、`unlessStopRequested` | [组合指南](combinators.zh-CN.md) · [测试](../tests/sequence.zig) |
| 汇合并发工作 | `whenAll`、`whenAny`、`intoVariant`、`whenAllWithVariant`、`finishWith`、`retire` | [调度与并发](combinators.zh-CN.md) · [导出入口](../src/root.zig) |
| 批量计算 | `bulk`、`bulkChunked`、`bulkUnchunked`、`parallel`、`sequenced` | [执行策略](scopes.zh-CN.md) |
| 重复执行 | `repeat`、`repeatUntil`、`getRepeatInlineRounds`、`setRepeatInlineRounds` | [调度与并发](combinators.zh-CN.md) · [Repeat 实现](../src/algorithms/repeat.zig) |
| 调度任务 | `schedule`、`startsOn`、`continuesOn`、`ThreadPool`、`RunLoop`、`InlineScheduler`、`TrampolineScheduler`、`scheduleFrom`、`on`、`onWith`、`getCompletionScheduler`、`affine` | [调度与并发](combinators.zh-CN.md) · [调度器](../src/schedulers/) |
| 查询 operation 钩子 | `protocol.operation.hasReset(Op)`、`protocol.operation.hasDeinit(Op)`、`execution.cleanup.ResetResult(Op)`、`execution.cleanup.DeinitResult(Op)` | [生命周期 sender](lifetimes.zh-CN.md#生命周期-sender) · [实现](../src/protocol/operation.zig) |
| 组合生命周期钩子 | `execution.cleanup.resetOperation`、`execution.cleanup.resetOperations`、`execution.cleanup.cleanupOperation`、`execution.cleanup.cleanupOperations`、`execution.cleanup.ResetResult`、`execution.cleanup.ResetAllResult`、`execution.cleanup.DeinitResult`、`execution.cleanup.DeinitAllResult` | [组合子操作](lifetimes.zh-CN.md#组合子操作) |
| 等待或手动连接 | `syncWait`、`syncWaitWithVariant`、`execution.connect.connectInto`、`execution.connect.Connection`、`execution.cleanup.discardSender` | [稳定存储](lifetimes.zh-CN.md) · [连接协议](../src/execution/connect.zig) |
| 查询环境或取消 | `readEnv`、`readAllocator`、`protocol.environment.Environment`、`protocol.environment.StartSchedulerOf`、`protocol.environment.Env`、`protocol.environment.UnstoppableEnv`、`protocol.stop_token.StopSource`、`protocol.stop_token.StopCallback`、`withStopToken`、`writeEnv`、`unstoppable` | [环境与取消](lifetimes.zh-CN.md) · [环境类型](../src/protocol/environment.zig) |
| 共享结果或管理任务 | `split`、`splitWithScheduler`、`CountingScope`、`SimpleCountingScope`、`spawn`、`spawnFuture`、`associate`、`letAsyncScope`、`AsyncScopeToken` | [执行与所有权](lifetimes.zh-CN.md) · [计数作用域](../src/scopes/) |

`ex.Values(.{T, U})` 从字段类型构造元组类型。 `protocol.sender.ValuesOf(S)` 返回完整成功元组类型，`protocol.sender.ValueOf(S)` 用于查询只有一个成功值时的字段类型。 `protocol.operation.OperationOf(S, R)` 查询 sender 对指定 receiver 的具体 operation 类型。 `protocol.sender.WaitResult(S)` 返回该 sender 的 `syncWait` 返回类型。[类型查询](../src/protocol/root.zig)

在泛型 `setValue` 中，用 `ex.meta.canError(@TypeOf(result))` 在编译期判断本次交付能否失败。传入结果类型。`error{}!T` 和普通值返回 `false`，非空错误集、`anyerror` 和相应的错误联合返回 `true`。`ex.meta.ErrorSet(T)` 提取最外层错误集。成功元组内部的错误联合仍然是普通数据。

## I/O 与协调

| 命名空间 | 入口 | 指南与源码 |
|---|---|---|
| `ex.io` | 裸 fd 操作、`For`、`copy`、`readable`、`writable`、`Worker` | [文件与管道](files.zh-CN.md) · [I/O 导出](../src/io/root.zig) |
| `ex.net` | `Endpoint`、`Address`、`preconnection`、`framing`、`BufferPool`、`BufferLease`、`Received`、`MessageContext` | [网络](networking.zh-CN.md) · [网络导出](../src/net/root.zig) |
| `ex.fs` | `File`、`Dir`、`open`、`openDir`、`openFile` | [文件 I/O](files.zh-CN.md) · [文件系统导出](../src/fs/root.zig) |
| `ex.io.pipe` | `open`、`openInto`、`readable`、`writable`、`copy` | [管道](files.zh-CN.md) · [管道导出](../src/io/pipe.zig) |
| `ex.time` | `Instant`、`sleepFor`、`sleepUntil`、`withTimeout`、`withDeadline`、`timer` | [定时器](coordination.zh-CN.md) · [定时器导出](../src/time/root.zig) |
| `ex.sync` | `Channel(T)`、`channel`、`Semaphore` | [队列和许可](coordination.zh-CN.md) · [同步原语导出](../src/sync/root.zig) |
| `ex.IoUring` | `init`、`getScheduler`、`shutdown`、`deinit`、`ProvidedBufferPool`、`RecvLoop` | [驱动](io_uring.zh-CN.md) · [Context 实现](../src/backends/io_uring/context.zig) |

## 完成值与常见错误

| 结果 | 含义 |
|---|---|
| `syncWait` 返回 `null` | Sender 以 stopped 完成。 |
| `channel.receive()` 成功值为 `.{null}` | 已关闭的通道已经排空。 |
| 文件或流读取返回零字节 | 用非空缓冲区读取时表示 EOF。报文 API 也允许零长度报文。 |
| `UnexpectedEof` | 精确读取在填满非空目标前到达 EOF。 |
| `WriteZero` | 完整写入尚未结束，但本次写入无进展。 |
| `ResourceClosed` | 资源视图无法建立新的借用。 |
| `ResourceAlreadyTaken` | 资源已从当前交接槽取走。 |
| `ResourceBusy` | Owner 仍有未收尾的借用，或目标 owner 已持有资源。 |
| `TimedOut` | 截止时间已到，或底层操作返回超时。 |
| `WorkerQueueFull` | 阻塞 worker 已达到接纳上限。 |
| `MissingAllocator` | 操作需要分配器，环境没有提供。 |
| `ContextClosed` | io_uring context 关闭期间拒绝提交。 |

参见[集成测试](../tests/async_io_uring.zig)与[可运行示例](../examples/)。
