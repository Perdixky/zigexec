# 异步作用域与 Sender

[English](scopes.md) · **简体中文** · [文档目录](README.zh-CN.md)

分支数固定时用 `whenAll`，运行时陆续出现的新任务用 `letAsyncScope`。每次 `spawn` 只启动一次操作。下面这段代码用 `repeatUntil` 明确重复的是接入过程。

```zig
// 简化自 examples/async_echo.zig 的 AcceptLoop.call。
return ex.sequence(.{
    permits.acquireOwnedPermit(),
    listener.acceptOwned(),
})
    .then(Spawn, spawn)
    .uponError(printTransientAcceptError, .{})
    .repeatUntil();
```

最外层的 `syncWait` 在创建 context 的线程上驱动 [io_uring](io_uring.zh-CN.md#驱动事件循环)。作用域复用这个循环，等待所有子任务收尾。

[async_echo.zig](../examples/async_echo.zig) 用 `pc.listen(...).letValue(Serve, ...)` 保证最后一个会话清理结束前监听器一直有效。`Spawn.call` 接收拥有型 Permit 和 Pending，启动会话，再返回是否停止接入。

```zig
var session = permit.move().hold()
    .letValue(pending.move().open().letValue(Session, .{ .args = self.echo_args }), .{})
    .uponError(printError, .{});
errdefer ex.execution.cleanup.discardSender(&session);
try self.sessions.spawn(session);
```

```sh
zig build run-async-echo -Dtls=false -- 9000 --max-connections 128
```

[P3149R11 §4.4](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3149r11.html) 给出了逐连接 `spawn` 的监听循环。示例中，scope 负责等待会话结束，`sync.Semaphore` 限制同时占用的连接数。默认回显直接读写，只有 `--queued` 和 `--pooled` 才会在同一连接的读写分支之间创建[有界通道](coordination.zh-CN.md)。

套接字清理完成后，许可才归还。若启动失败，调用方用 `errdefer` 丢弃未启动的会话。默认模式在发送结束后释放帧，再读下一帧。排队模式将收到的帧直接移交给通道。`--sessions N` 可在接纳 N 次后停止接入，等待已有会话完成。

## 生命周期与错误

- `letAsyncScope` 将 `ex.AsyncScopeToken` 和作用域内的 listener 视图作为回调参数。回调可以返回 `void`、sender 或两者的错误联合。主体先完成清理，再等待整个作用域，避免等待自身持有的登记。编译期拒绝从主体带出借用结果。
- `token.spawn(work)` 继承分配器和启动调度器，并接入作用域的取消请求。任务成功时返回空元组。第一个子任务错误会被记录并触发协作取消。连接错误应在会话内处理，避免影响其他连接。工厂失败、主体失败或停止时同样发出取消请求。主体成功后，已有子任务仍可派生新工作。
- `token.spawnFuture(work)` 立即启动工作，返回只可等待一次的 sender。在作用域内取结果或调用 `deinit()` 放弃。等待方取消时，已有结果优先交付，未完成时等待方可先收到 stopped。后台任务仍受作用域保护，直到完成清理。已就绪但未消费的 future 也持有登记。
- 保留显式的 `SimpleCountingScope` 和 `CountingScope`。`associate` 立即登记，延迟启动。`close` 结束接纳，`CountingScope.requestStop` 单独发出取消请求。销毁前启动并等待 `join()`。显式 `ex.spawn` 要求消化错误并提供分配器。接纳失败返回 `error.ScopeClosed`，调用方保留资源。`spawnFuture` 遇到关闭的作用域则接管输入并返回已停止的 future。

## 执行策略

```zig
const policy = ex.parallel(pool.getScheduler(), 4);
const work = ex.just(&output)
    .bulkChunked(policy, output.len, computeRange, .{})
    .bulkUnchunked(policy, output.len, normalize, .{});
```

`computeRange(begin, end, &output)` 处理互不重叠的左闭右开区间。成功时 `normalize(index, &output)` 对每个索引执行一次。每个分支各有一份回调，捕获的共享数据由调用者同步。并行度在编译期确定操作大小，空输入跳过调度，非空输入每个分支只调度一次。单分支直接启动，多个分支通过 `whenAll` 等待并传递取消。`ex.sequenced` 在当前线程运行一个分支。原有 `bulk(count, f, args)` 继续在上游完成线程执行。

## 提案与 Zig 实现的对应关系

| 依据 | 实现与边界 |
|---|---|
| [P2300R10](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2024/p2300r10.html) · [adaptors](https://eel.is/c++draft/exec.adapt) | `connectInto` 固定操作地址。每个 sender 只有一个 `Values` 元组。`intoVariant` 把整个元组放入 `.value`，`whenAllWithVariant` 保留每个元组。`stoppedAsOptional` 要求单值，`stoppedAsError` 把停止转换为指定的 Zig 错误。 |
| [P3149R11](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3149r11.html) · [P3815R1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3815r1.html) · [LWG 4504](https://cplusplus.github.io/LWG/issue4504) | token 用于登记，association 用 `take` 和 `deinit` 移交和释放登记。计数已经归零时，启动 join 会直接完成。 |
| [P3914R0](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3914r0.html) · [P3923R0](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3923r0.html) · [LWG 4540](https://cplusplus.github.io/LWG/issue4540) · [4568](https://cplusplus.github.io/LWG/issue4568) | future 有独立停止状态，先释放分配的节点再解除登记。结果与取消在同一把锁下决定交付方。Zig 在编译期固定 `Values`，没有 C++ 空环境下重新推导完成签名的问题。 |
| [P3296R6](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3296r6.html) | `letAsyncScope` 是基于后续提案的扩展。Zig 使用首个 `anyerror`，没有 C++ 异常转换或可变错误类型列表。 |
| [P3284R4](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3284r4.html) · [on](https://eel.is/c++draft/exec.on) · [affine](https://eel.is/c++draft/exec.affine) · [P4453R1](https://www9.open-std.org/JTC1/SC22/WG21/docs/papers/2026/p4453r1.html) | `writeEnv` 覆盖指定字段，`unstoppable` 替换子操作停止令牌。`on(scheduler, sender)` 完成后回到启动调度器，`onWith` 的子链回到上游成功调度器，`affine` 只保护返回调度，已知在调用线程内联完成时可省去这一步。`getSchedulerAllocator` 回退到 `getAllocator`。 |
| [P3481R5](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3481r5.html) · [P3826R5](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/p3826r5.html) · [when_all](https://eel.is/c++draft/exec.when.all) | 显式调度策略与 Zig 编译期回调特化。`whenAll` 转发停止请求并等待子任务完成。未实现全局可替换并行后端、协程 task 运行时或通用的 C++ 执行域转换系统。 |

`split`、`whenAny`、`repeatUntil` 和 `finishWith` 保留为 Zig 扩展。参见[作用域和 Sender 测试](../tests/structured.zig)与 [future 测试](../tests/spawn_future.zig)。

[完整的提案对照表](wg21.zh-CN.md)另列出各项修订的实现取舍、历史沿革和未实现部分。
