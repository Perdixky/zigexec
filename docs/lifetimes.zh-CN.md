# 执行与所有权

[English](lifetimes.md) · **简体中文** · [文档目录](README.zh-CN.md)

先分清三种生命周期。**Sender** 描述工作，**operation** 保存连接后的执行状态，**receiver** 在成功时可能接管结果。发出停止请求后，仍要等待清理完成。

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

放弃未连接的 sender 时调用一次 `ex.discardSender(&sender)`。调用 `connectInto` 后，资源由 operation 持有，即使没有启动也要清理。清理钩子应先移交或释放资源，再调用 continuation，因为回调可能立即销毁 operation。同步钩子可以接受泛型回调。异步钩子可以用 `ex.CleanupContinuation.init(self, resumeFn)` 保存两个机器字的恢复信息。

同步钩子可用 `ex.cleanupOperations(.{ &a, &b }, after)` 顺序执行。钩子需要保存后续步骤时，可使用下面的写法。序列按值保存最终回调，无须分配器。在 `after.run()` 前，序列和两个 operation 都要保持地址稳定。

```zig
var sequence = ex.cleanupSequence(.{ &a, &b }, after);
sequence.start();
```

## 成功值的唯一所有权

`ex.meta.containsOwned(T)` 递归检查元组、结构体、数组、可选值、错误联合和联合中的 `channel_owned` 句柄。指针只借用所指对象。联合应带标签，以便清理当前生效的字段。标记为拥有资源的句柄由自身的 `deinit` 负责释放内部资源。

- 将句柄交给 `just` 会生成一次性 sender。推荐用 `ex.just(handle.take())` 同时清空原句柄。放弃 sender 或清理未启动的 operation 都会释放它。
- 成功时，receiver 借用元组存储并接管其中的句柄。`then` 回调和 `letValue` 工厂接收句柄后，应将其继续移交或释放，出错时也要处理。`bulk` 每轮只借用输入，成功后由最终 receiver 接管。
- `whenAll` 出错或停止时会释放已经成功的分支所交付的句柄。`whenAny` 和超时组合会释放落败分支的句柄。如果取消使获胜结果无法交付，也会释放该结果。`split` 拒绝共享唯一拥有的结果，可先消费句柄或改用只能取走一次的 ticket。
- `spawnFuture` 成功返回时接管输入。作用域已关闭时会放弃输入并返回 stopped future。如果函数返回错误，调用方仍然拥有 sender。放弃 future 也会释放尚未交付的结果。

参见[所有权测试](../tests/ownership.zig)。

## 共享任务与作用域

- `split(allocator)` 在第一个订阅启动时执行一次上游，并向各订阅者交付缓存结果。借用的 sender 启动前须有一个共享 owner 存活。额外 owner 通过 `clone()` 取得，每个 owner 调用一次 `deinit()`。任一订阅者都可以请求停止共享上游。
- 最后一个引用释放时清理上游。成功交付 I/O 交接槽的订阅会持有共享状态直到订阅清理。所有订阅只能取走同一资源一次。 `splitWithScheduler` 为上游提供启动调度器，该调度器须存活到上游清理。
- `SimpleCountingScope` 统计关联任务，`CountingScope` 同时支持协作式停止（遵循 P3149 + P3815）。`close()` 停止接纳新任务，`requestStop()` 请求取消，`join()` 等待关联任务收尾。挂起的 join 使用环境中的启动调度器。环境缺少调度器时，`syncWait` 会提供一个。
- `spawn(sender, scope.getToken(), env)` 启动独立拥有的任务。提供分配器，并在 spawn 前处理子任务的错误与成功值。
- `spawnFuture(sender, scope.getToken(), env)` 立即在作用域内启动后台任务，并返回可直接组合的值所有权一次性 sender 来观测结果（支持 `move()` 移交所有权，以及未消费时通过 `deinit()` 取消并放弃）。
- `associate(sender, scope.getToken())` 立即建立作用域关联并返回可直接组合的值所有权一次性 sender（支持 `move()`、`clone()`、`isEngaged()`，以及未连接时的 `deinit()`）。只有可重复且不持有连接前资源的内层 sender 才支持克隆，可用 `ex.meta.isCloneable(S)` 检查。自定义 scope token 与 association 由 `meta.isScopeToken` 与 `meta.isScopeAssociation` 在编译期校验。

参见[计数作用域示例与测试](../tests/counting_scope.zig)、[共享任务测试](../tests/shared.zig)和[公开接口](../src/root.zig)。

## I/O 资源交接

普通场景优先使用资源拥有型 sender（`fs.open`、`fs.openDir`、`pipe.open`、`pc.listen`、`pc.initiate`、`listener.accept`、`sync.channel`）：它们在值通道交付标记了 `borrowed_result` 的借用视图，并在 `.retire()` 或外层清理时异步关闭，编译期禁止视图逃逸出 `syncWait` 或 `retire`。独立取得的资源可以作为交接槽留给下游取用。

`fs.openFile` 等显式获取接口通过一次性交接槽传递所有权。在后续操作中取走它。 `syncWait` 在编译期检查返回值是否还含有 I/O 交接槽。这个示例中的 owner 在 `syncWait` 返回后仍然存活。

```zig
const C = *ex.IoUring;
const File = ex.fs.File(C);
const Open = ex.fs.OpenFile(C);
const Take = struct {
    owner: *File,
    pub fn call(self: @This(), ticket: ex.meta.ValueOf(Open)) !void {
        try ticket.take(self.owner);
    }
};

var owner: File = .{};
const open = ex.fs.openFile(ctx, ex.fs.cwd, "/dev/null", .{});
_ = (try open.then(Take, .{&owner}).syncWait(.{})) orelse return;
const close: File.Close = owner.close();
_ = try close.syncWait(.{});
```

`owner.view()` 借用打开的句柄。 `owner.close()` 返回一个 sender，运行后会停止接纳借用、请求取消在途请求，并在它们收尾后关闭描述符。复用 owner 存储前先等关闭完成。要交还裸 fd，可在借用全部收尾后调用 `owner.release()`。

## 选择生命周期边界

| 场景 | 边界 |
|---|---|
| 等待一个普通结果 | `syncWait` |
| 访问 chunk 或目录条目 | 当前 handler 完成且清理结束 |
| 把独立拥有的 fd 交给常规代码 | 在 continuation 里从交接槽取走 fd |
| 生产任务运行时启动独立子任务 | 显式计数作用域及 join |
| 释放自定义任务的存储 | 收到终止信号并完成 operation 清理 |

[生命周期测试](../tests/lifetime.zig)覆盖跨调度器借用值。[异步 I/O 测试](../tests/async_io.zig)展示了共享交接槽、嵌套打开文件和异步 cleanup。

## 实现自定义 sender

这个 sender 在启动时交付结果。成功元组保存在 operation 中，通知 receiver 是对 operation 的最后一次访问。

```zig
const Number = struct {
    value: i64,
    pub const Values = ex.Values(.{i64});
    pub const can_error = false;

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.TypedReceiver(Values, R),
            result: Values,

            pub fn start(self: *@This()) void {
                self.receiver.setValue(&self.result);
            }
        };
    }

    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver), .result = .{self.value} };
    }
};

const result = (try ex.asSender(Number{ .value = 7 }).syncWait(.{})).?;
```

对于延后完成的 I/O，在提交请求前注册取消，在发出终止信号前注销。如果 sender 在完成后仍持有资源，实现 `cleanup(self, continuation)`，等资源释放后调用一次 `continuation.run()`。参见 [I/O sender](../src/io/sender.zig)和[清理辅助函数](../src/execution/cleanup.zig)。
