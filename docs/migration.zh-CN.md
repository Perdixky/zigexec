# 升级指南

[English](migration.md) · **简体中文** · [文档目录](README.zh-CN.md)

## v0.2.0 之后的开发版（尚未发布）

**破坏性变更。** `ex.pipe.chain` 和 `ex.pipe.Chain` 已删除。请按执行顺序从左到右直接串联各个阶段。

| v0.2.0 | 开发版 |
|---|---|
| `ex.pipe.chain(ex.pipe.take(5), ex.pipe.chunk(3))` | `ex.pipe.take(5).chunk(3)` |
| `ex.pipe.Chain(ex.pipe.Take, ex.pipe.Chunk(3))` | `ex.pipe.Take.Chunk(3)` |

用 `through` 插入回调时，[捕获规则与 `then` 相同](combinators.zh-CN.md#函数与回调结构体)。传函数写作 `.through(time, .{2})`，传结构体类型写作 `.through(Time, .{2})`，无需先构造实例。接入 `Decode` 这样的自定义游标时写作 `.through(Decode, .{})`。阶段顺序如何影响输出，见[数据流水线](pipelines.zh-CN.md)。

## 升级到 0.2

先检查跨队列传递的值，以及回调结束后还要使用的值。0.2 会在编译期检查更多所有权约束，包括嵌在其他类型里的唯一句柄。

### 选择发送方式

| 传入队列的值 | 调用 | 谁负责释放 |
|---|---|---|
| `u32` 等独立值 | `channel.send(value)` | 无需释放。 |
| `BufferLease` 或 `OwnedMessage` | `channel.sendOwned(&item)` | 成功接纳后由接收方负责，失败则仍由调用方负责。 |
| 流水线里借用的切片 | `channel.borrowedWriter()` | 原所有者要让存储持续有效，直到交付与清理完成。 |

队列满时，发送操作需要等待。完成前请保持原句柄地址稳定。若在接纳前取消，句柄仍然有效。详见[将句柄移交给通道](pipelines.zh-CN.md#将句柄移交给通道)。

### 检查结果的生命周期

- **分批**　先将借用的输入转换为独立值，再调用 `chunk`。
- **共享**　在 `split` 之前消费唯一结果。克隆关联的 sender 前检查 `ex.meta.isCloneable(S)`。
- **重复**　每次移交都要创建新的 sender。`sendOwned` 只能运行一次。
- **放弃任务**　对尚未连接的 sender 调用一次 `ex.discardSender(&sender)`。连接后即使没有启动，也要清理 operation。

竞速落败、停止请求和 future 的处理方式见[成功值的唯一所有权](lifetimes.zh-CN.md#成功值的唯一所有权)。

### 兼容名称

| 原有写法 | 0.2 推荐写法 |
|---|---|
| `ex.sender(source, pipe, sink)` | `ex.pipeline(source, pipe, sink)` |
| POSIX 管道的 `ex.pipe.open` | `ex.io.pipe.open` |
| `setReceivePool` | `preferReceivePool` |

这些旧名称仍可使用。接收缓冲池和[排队回显](networking.zh-CN.md#选择缓冲区策略)使用的消息池彼此独立。运行 `zig build test-all`，并覆盖接纳前取消和成功移交后清理两种情形。
