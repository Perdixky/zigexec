# 升级指南

[English](migration.md) · **简体中文** · [文档目录](README.zh-CN.md)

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

原先传入缓冲区的接收调用改用 `stream.receiveInto(&buffer, options)`。使用 `stream.receive(options)` 时，连接复用建连时从环境获得的分配器。处理函数接收 `Stream.Borrowed`，在 `.eof` 时返回交付 `true` 的 sender。成功接收会自动消费当前帧。参见[回显示例](networking.zh-CN.md)。

### 自定义 receiver 和 sender

使用 `ex.connectInto(&operation, &sender, &receiver)` 转移可变 sender 的所有权。交付结果后，接收方可能立即销毁 operation，因此须在调用 `setValue` 或 `setStopped` 前完成清理，之后不要再访问 `self`。

将成功和失败处理合并到 `pub fn setValue(self: *Self, result: Errors!ex.ValueRef(Values)) void` 中，用 `result catch |err|` 处理失败，保留 `setStopped()`。发送端用 `self.receiver.setValue(err)` 交付错误。删除原有的错误能力和一次性执行标记。普通作用域的 `spawn` 在实际交付处检查错误集，仍可能失败的任务需要先用 `uponError` 或 `letError` 恢复。见[自定义 receiver 示例](lifetimes.zh-CN.md#operation-的稳定地址)。

`repeat()` 和 `repeatUntil()` 复用已连接的 operation，即使它实现了清理钩子。需要在各轮之间执行的工作应移到 [`reset`](lifetimes.zh-CN.md#在-repeat-中复用-operation)。异步重置完成时调用一次 `after.run()`。

## 升级到 0.2

先检查跨队列传递的值，以及回调结束后还要使用的值。0.2 会在编译期检查更多所有权约束，包括嵌在其他类型里的唯一句柄。

### 选择发送方式

| 传入队列的值 | 调用 | 谁负责释放 |
|---|---|---|
| `u32` 等独立值 | `channel.send(value)` | 无需释放。 |
| `BufferLease` 或 `OwnedMessage` | `channel.sendOwned(&item)` | 成功接纳后由接收方负责，失败则仍由调用方负责。 |

队列满时，发送操作需要等待。完成前请保持原句柄地址稳定。若在接纳前取消，句柄仍然有效。

### 检查结果的生命周期

- **共享**　在 `split` 之前消费唯一结果。克隆关联的 sender 前检查 `ex.meta.isCloneable(S)`。
- **重复**　每次移交都要创建新的 sender。`sendOwned` 只能运行一次。
- **放弃任务**　对尚未连接的 sender 调用一次 `ex.discardSender(&sender)`。连接后即使没有启动，也要清理 operation。

竞速落败、停止请求和 future 的处理方式见[成功值的唯一所有权](lifetimes.zh-CN.md#成功值的唯一所有权)。

推荐通过 `preferReceivePool` 设置接收缓冲池。接收缓冲池和[排队回显](networking.zh-CN.md#选择缓冲区策略)使用的消息池彼此独立。运行 `zig build test-all`，并覆盖接纳前取消和成功移交后清理两种情形。
