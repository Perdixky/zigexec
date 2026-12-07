# 执行与所有权

[English](lifetimes.md) · **简体中文** · [首页](../README.zh-CN.md)

## 环境与取消

无需额外环境的任务可用 `syncWait(.{})`。依赖执行环境进行分配时，传入 `.{ .allocator = allocator }`。流水线可用 `readEnv()` 或 `readAllocator()` 查询环境。 `IoUring.init`、`split` 等入口接收各自的分配器，分配器须存活到相关资源释放。

取消时，把 `StopSource` 放在稳定地址，将 token 放进环境或传给 `withStopToken`，再调用 `requestStop()`。停止是协作式的。数据和 operation 存储必须保留到完成与清理结束。等待停止请求和回调都退出后，再销毁 source。

停止回调可能在注册过程中同步执行，也可能由请求停止的线程执行。注销时会等其他线程上的回调退出。自定义 receiver 确定无需取消时，可用 `UnstoppableEnv` 省去停止回调存储。

## Operation 的稳定地址

自定义 sender 声明 `Values`、`Operation(R)` 和 `connectInto(out, receiver)`。Receiver 提供 `getEnv()`、`setValue(*const Values)`、`setError(anyerror)` 和 `setStopped()`。连接操作在最终地址构造具体 operation，调用 `start()` 后开始执行。

```zig
var operation: ex.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
ex.connectInto(&operation, sender, &receiver);
operation.start();
```

从连接到清理结束，operation 的地址须保持稳定。完成回调可以销毁 operation。只发出一次终止信号，并把通知 receiver 作为最后一次访问。成功值借用 operation 存储。拥有独立生命周期的值可以复制，I/O 交接槽须在持有它的 operation 清理前取走资源。

手动管理 connection 时，在消费结果后、释放或复用存储前运行 `cleanupOperation(&operation, continuation)`。清理可以异步完成。 `syncWait` 在调用线程驱动 RunLoop 直到清理结束，并复制完成元组。指针和 slice 的副本仍指向原存储。

## 共享任务与作用域

- `split(allocator)` 在第一个订阅启动时执行一次上游，并向各订阅者交付缓存结果。借用的 sender 启动前须有一个共享 owner 存活。额外 owner 通过 `clone()` 取得，每个 owner 调用一次 `deinit()`。任一订阅者都可以请求停止共享上游。
- 最后一个引用释放时清理上游。成功交付 I/O 交接槽的订阅会持有共享状态直到订阅清理。所有订阅只能取走同一资源一次。 `splitWithScheduler` 为上游提供启动调度器，该调度器须存活到上游清理。
- `SimpleCountingScope` 统计关联任务，`CountingScope` 同时支持协作式停止。 `close()` 停止接纳新任务，`requestStop()` 请求取消，`join()` 等待关联任务收尾。挂起的 join 使用环境中的启动调度器。环境缺少调度器时，`syncWait` 会提供一个。
- `spawn(sender, scope.getToken(), env)` 启动独立拥有的任务。提供分配器，并在 spawn 前处理子任务的错误与成功值。 `runInScope(scope, producer)` 在生产任务结束后关闭作用域并等待任务收尾。生产任务出错或停止时，还会请求取消活动子任务。
- `associate` 为惰性任务显式建立作用域关联。用 `sender()` 借用关联，或用 `takeSender()` 在启动时转移关联。

参见[计数作用域示例与测试](../tests/counting_scope.zig)、[共享任务测试](../tests/shared.zig)和[公开接口](../src/root.zig)。
