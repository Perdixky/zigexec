# Sender 组合

[English](combinators.md) · **简体中文** · [首页](../README.zh-CN.md)

Sender 描述一次执行。完成时会交付成功元组、错误或 stopped 信号。同步代码可以用 `syncWait` 启动 sender 并等待结果，成功时返回元组，停止时返回 `null`，失败时返回错误。

## 值与后续操作

`just(42)` 交付一个值，`just(.{ a, b })` 交付两个值，`just(.{})` 交付空元组。未显式指定类型的整数与浮点数默认使用 `i64` 与 `f64`。下游要求其他类型时使用 `@as`。

| 操作 | 行为 |
|---|---|
| `then(Callback, captures)` | 成功时调用回调。返回值成为下一个成功值，`void` 产生空元组，错误进入错误通道。 |
| `letValue(Factory, captures)` | 成功时调用工厂，并运行返回的 sender。工厂也可以直接返回错误。 |
| `letValue(sender, .{})` | 上游成功后运行已构造的 sender。 |
| `letValue(ex.upstream().…, .{})` | 将后续操作绑定到最近一层 `letValue` 的输入。 |
| `uponError` / `uponStopped` | 在对应完成通道调用回调来恢复执行。 |
| `letError` / `letStopped` | 用工厂返回的 sender 恢复执行。 |

回调结构体声明 `pub fn call(self, ...)` 或 `callTuple(self, args)`。 `then` 或 `letValue` 的第二个参数初始化捕获字段，完成元组提供剩余参数。普通函数用 `ex.Fn(function)` 适配，也可通过 `ex.bind(function, captures)` 绑定前置参数。回调在启动后执行。

局部变量可以推导类型。函数返回值和结构体字段可使用 `ex.Just(.{i64}).Then(Double)` 等命名类型。 `ex.meta.ValuesOf`、`OperationOf` 与 `ReturnOf` 可在编译期查询具体类型。参见[类型示例](../tests/type_api.zig)和[并行任务示例](../examples/pipeline.zig)。

## 调度与并发

- `startsOn(scheduler)` 将启动交给调度器，`continuesOn(scheduler)` 将上游完成信号交给调度器。用 `schedule` 插入显式调度步骤。
- `whenAll(.{ a, b })` 按输入顺序拼接子任务的成功值。失败或停止时会请求取消其他子任务并等待它们收尾。
- `whenAny` 接受 sender 元组或命名结构体。获胜分支成功时返回一个带标签的 union，内部保存该分支的成功元组。获胜分支出错或停止时，直接转发对应信号。竞速会等其他分支收尾。命名字段便于编写分支处理。
- `repeat()` 重复运行成功值为空的 sender，直至其出错或停止。 `repeatUntil()` 在 sender 返回 `false` 时继续，返回 `true` 时以空元组完成。每一轮在复用 operation 存储前完成清理。同步循环可用 `setRepeatInlineRounds` 调节每个 trampoline 栈帧的执行轮数。

多个订阅者共享任务时，参见[执行与所有权](lifetimes.zh-CN.md)。超时与定时器见[异步 I/O](io_uring.zh-CN.md)。
