# Sender 组合

[English](combinators.md) · **简体中文** · [文档目录](README.zh-CN.md)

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

## 函数与回调结构体

`then`、`letValue` 和 `bulk` 的回调参数都可以传函数或**结构体类型**，后面跟捕获值，没有捕获时写 `.{}`。[流水线](pipelines.zh-CN.md)的 `pipe.through`、`pipe.map`、`pipe.filter`、`source.pull` 和 `sink.push` 也遵循同一套规则。下面两个 sender 启动后都得到 `6`。

```zig
fn time(y: u32, x: u32) u32 {
    return x * y;
}
const Time = struct {
    y: u32,
    pub fn call(self: @This(), x: u32) u32 {
        return x * self.y;
    }
};

const input = ex.just(@as(u32, 3));
const by_fn = input.then(time, .{2});
const by_type = input.then(Time, .{2});
```

- 函数先接收捕获值，再接收上游值。这里调用 `time(2, 3)`，字面量 `2` 按形参类型推导为 `u32`。对于 `anytype` 形参，未指定类型的整数和浮点数默认使用 `i64` 和 `f64`。
- 结构体直接传类型 `Time`。元组按声明顺序初始化字段，也可以用 `.{ .y = 2 }` 指定字段名。`call` 在 `self` 之后接收上游值。

显式声明类型时，函数写作 `.Then(time, .{u32})`。结构体字段已经声明了捕获类型，写作 `.Then(Time, .{})`。无捕获函数、sender 和表达式也传 `.{}`。

局部变量可以推导类型。函数返回值和结构体字段可使用 `ex.Just(.{i64}).Then(Double, .{})` 等命名类型。 `ex.meta.ValuesOf`、`OperationOf` 与 `ReturnOf` 可在编译期查询具体类型。参见[类型示例](../tests/type_api.zig)和[并行任务示例](../examples/pipeline.zig)。

## 调度与并发

- `startsOn(scheduler)` 将启动交给调度器，`continuesOn(scheduler)` 将上游完成信号交给调度器。用 `schedule` 插入显式调度步骤。
- `whenAll(.{ a, b })` 按输入顺序拼接子任务的成功值。失败或停止时会请求取消其他子任务并等待它们收尾。
- `whenAny` 接受 sender 元组或命名结构体。分支的成功元组类型相同时直接转发该元组。存在多种成功元组时，Zig 使用带标签的 union，每种元组类型用首次出现的分支名标记。获胜分支出错或停止时，直接转发对应信号。启动前已取消会直接停止。所有分支收尾时若已收到外部取消，则以 stopped 完成。命名字段便于编写分支处理。
- `repeat()` 重复运行成功值为空的 sender，直至其出错或停止。 `repeatUntil()` 在 sender 返回 `false` 时继续，返回 `true` 时以空元组完成。每一轮在复用 operation 存储前完成清理。同步循环可用 `setRepeatInlineRounds` 调节每个 trampoline 栈帧的执行轮数。

多个订阅者共享任务时，参见[执行与所有权](lifetimes.zh-CN.md)。超时与定时器见[定时器、队列与许可](coordination.zh-CN.md)。

## 转换值与启动后续工作

回调结构体的捕获字段可用来配置该步骤。以下示例捕获 `20`，读到上游的 `21` 后计算得到 `41`。

```zig
const Add = struct {
    amount: i64,
    pub fn call(self: @This(), value: i64) i64 {
        return value + self.amount;
    }
};
const value = (try ex.just(21).then(Add, .{20}).syncWait(.{})).?[0];
```

需要根据输入决定执行哪个 sender 时使用工厂。例如，第一次传输的长度可以决定下一次 I/O 使用哪个 slice。[文件示例](../examples/io_uring.zig)用这个方式精确读回刚写入的字节。如果工厂把自己的缓冲区借给异步子任务，参见[执行与所有权](lifetimes.zh-CN.md)。

复用上一个示例中的 `Add`，构造一条子链。 `upstream()` 接收外层 `letValue` 的成功值。

```zig
const DoubleLater = struct {
    pub fn call(_: @This(), input: i64) ex.Just(.{i64}) {
        return ex.just(input * 2);
    }
};
const Body = ex.Upstream.LetValue(DoubleLater, .{}).Then(Add, .{});
const body: Body = ex.upstream().letValue(DoubleLater, .{}).then(Add, .{1});
const result = (try ex.just(20).letValue(body, .{}).syncWait(.{})).?[0];
```

工厂返回一个产生 `40` 的 sender，后面的 `then` 再将它加到 `41`。

回调返回的元组是一个结果值，下游可用一个元组参数接收。 `just(.{ a, b })` 或 `whenAll` 则可以产生多个独立参数。

| 表达式 | 成功参数 |
|---|---|
| `ex.just(.{})` | 无 |
| `ex.just(.{@as(i64, 7), true})` | 一个 `i64` 和一个 `bool` |
| `ex.whenAll(.{ ex.just(7), ex.just(true) })` | 一个 `i64` 和一个 `bool` |
| `ex.whenAny(.{ .value = ex.just(7), .fallback = ex.just(true) })` | 一个包含 `.value`、`.fallback` 分支的 union |

## 读取竞速结果

```zig
const race = ex.whenAny(.{
    .number = ex.just(42),
    .fallback = ex.just(false),
});
if (try race.syncWait(.{})) |values| {
    switch (values[0]) {
        .number => |tuple| std.debug.print("number: {d}\n", .{tuple[0]}),
        .fallback => |tuple| std.debug.print("fallback: {}\n", .{tuple[0]}),
    }
}
```

示例里的分支同步完成。要将工作分给线程池，在相应分支上使用 `startsOn(pool.getScheduler())`。[并行平方求和示例](../examples/pipeline.zig)展示了独立计算与最终汇总。

## 按完成通道处理失败

在 `then` 或工厂中返回错误即可让该步骤失败。只需计算替代值时用 `uponError`，恢复过程还要执行另一个 sender 时用 `letError`。需要单独处理 stopped 时用 `uponStopped` 或 `letStopped`。[`time.withTimeout`](coordination.zh-CN.md) 的超时走错误通道。外部取消赢得竞速时走 stopped 通道。
