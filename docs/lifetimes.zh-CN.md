# 执行与所有权

[English](lifetimes.md) · **简体中文** · [文档目录](README.zh-CN.md)

先分清三种生命周期。**Sender** 描述工作，**operation** 保存连接后的执行状态，**receiver** 在成功时可能接管结果。发出停止请求后，仍要等待清理完成。

## 环境与取消

无需额外环境的任务可用 `syncWait(.{})`。依赖执行环境进行分配时，传入 `.{ .allocator = allocator }`。操作可用 `readEnv()` 或 `readAllocator()` 查询环境。 `IoUring.init`、`split` 等入口接收各自的分配器，分配器须存活到相关资源释放。

取消时，把 `StopSource` 放在稳定地址，将 token 放进环境或传给 `withStopToken`，再调用 `requestStop()`。停止是协作式的。数据和 operation 存储必须保留到完成与清理结束。等待停止请求和回调都退出后，再销毁 source。

停止回调可能在注册过程中同步执行，也可能由请求停止的线程执行。注销时会等其他线程上的回调退出。自定义 receiver 确定无需取消时，可用 `UnstoppableEnv` 省去停止回调存储。

## Operation 的稳定地址

自定义 sender 声明 `Values`、`Operation(R)` 和 `connectInto(out, receiver)`。Receiver 提供 `getEnv()`、`setValue(self, result: Errors!ex.ValueRef(Values)) void` 和 `setStopped()`。成功和失败都通过 `setValue` 的参数交付，停止单独通知。

```zig
const Receiver = struct {
    const Values = ex.Values(.{i32});
    outcome: ?(error{Invalid}!i32) = null,

    pub fn getEnv(_: *@This()) ex.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(self: *@This(), result: error{Invalid}!ex.ValueRef(Values)) void {
        const values = result catch |err| {
            self.outcome = err;
            return;
        };
        self.outcome = values[0];
    }
    pub fn setStopped(self: *@This()) void {
        self.outcome = null;
    }
};
```

在 operation 中使用 `ex.TypedReceiver(Values, R)`。成功时调用 `self.receiver.setValue(&self.output)`，失败时调用 `self.receiver.setValue(error.Invalid)`，已有 `Errors!ex.ValueRef(Values)` 时可直接传入。需要透传错误集的泛型 receiver 可以接收 `result: anytype`，需要按值接管元组时可接收 `Errors!Values`。

手动连接要求可变的 sender。将 operation 连接到最终地址，再调用 `start()`。

```zig
var sender = ex.just(@as(i32, 42));
var receiver = Receiver{};
var operation: ex.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
ex.connectInto(&operation, &sender, &receiver);
operation.start();
operation.deinit();
```

`ex.connectInto` 拒绝按值传入 sender 或传入 `*const S`。上例在连接时就把 sender 移入 operation。使用 `ex.asSender` 包装后，直接调用 `sender.connectInto(&child, receiver)` 也会消费原变量。自定义实现仍然声明 `pub fn connectInto(self: Self, out: anytype, receiver: anytype) void`，此时 `self` 已经接管所有权。

- 若 sender 实现了 `pub fn move(self: *Self) Self`，连接时调用一次。需要保留 `defer sender.deinit()` 时，钩子应让原变量进入可安全清理的空状态。`associate` 和 `spawnFuture` 都这样做。
- 没有钩子时，框架取走整个值并将源置为 `undefined`。重新赋值前，禁止读取、再次连接或清理该变量。Zig 不会静态阻止这些操作，也不会使先前的副本失效。需要第二个连接时重新构造 sender，或在移动前调用该类型提供的 `clone()`。
- `then`、`syncWait`、`spawn` 等按值入口仍可直接接收临时表达式。它们无法清空调用方的变量。已有具名资源的 sender 可用 `sender.move().syncWait(.{})` 显式移交。对于可能在连接前失败的 `spawn`，应保留调用方的失败清理，成功后才放弃所有权。

构造含运行时字段的完成元组时，给 operation 添加 `output: Values = undefined` 字段，然后调用 `self.receiver.setValueInto(&self.output, .{value})`。这样可保留稳定的元组地址，并绕过 [Zig 37975](https://codeberg.org/ziglang/zig/pulls/37975) 涉及的元组引用问题。已有稳定元组时直接使用 `setValue(&self.output)`。

从连接到清理结束，operation 的地址须保持稳定。完成回调可以销毁 operation。只发出一次终止信号，并把通知 receiver 作为最后一次访问。成功元组的存储可以借用。含唯一资源的元组使用可变的 `ex.ValueRef(Values)`，消费它的 receiver 用 `ex.moveValue(values)` 取走资源。按值接收时框架自动移动。I/O 交接槽须在持有它的 operation 清理前取走资源。

手动管理 connection 时，在消费结果后、释放或复用存储前运行 `cleanupOperation(&operation, continuation)`。清理可以异步完成。 `syncWait` 先取走成功结果，再在调用线程驱动 RunLoop 直到清理结束。指针和 slice 仍指向原存储。

放弃未连接的 sender 时调用一次 `ex.discardSender(&sender)`。调用 `connectInto` 后，资源由 operation 持有，即使没有启动也要清理。清理钩子应先移交或释放资源，再调用 continuation，因为回调可能立即销毁 operation。同步钩子可以接受泛型回调。异步钩子可以用 `ex.CleanupContinuation.init(self, resumeFn)` 保存两个机器字的恢复信息。

同步钩子可用 `ex.cleanupOperations(.{ &a, &b }, after)` 顺序执行。钩子需要保存后续步骤时，可使用下面的写法。序列按值保存最终回调，无须分配器。在 `after.run()` 前，序列和两个 operation 都要保持地址稳定。

```zig
var sequence = ex.cleanupSequence(.{ &a, &b }, after);
sequence.start();
```

## 成功值的唯一所有权

`ex.meta.containsOwned(T)` 递归检查元组、结构体、数组、可选值、错误联合和联合中的唯一资源。普通结果类型提供 `move(*T) T` 或 `deinit(*T) void` 即可自动识别。也支持 `owned_value` 和 `channel_owned`。指针只借用所指对象。联合应带标签，以便清理当前生效的字段。

- 将句柄交给 `just` 会生成一次性 sender。推荐用 `ex.justMove(&handle)` 同时清空原句柄。放弃 sender 或清理未启动的 operation 都会释放它。
- 成功时，receiver 借用元组存储并接管其中的句柄。`then` 回调和 `letValue` 工厂接收句柄后，应将其继续移交或释放，出错时也要处理。`bulk` 每轮只借用输入，成功后由最终 receiver 接管。
- `whenAll` 出错或停止时会释放已经成功的分支所交付的句柄。`whenAny` 和超时组合会释放落败分支的句柄。如果取消使获胜结果无法交付，也会释放该结果。`split` 拒绝共享唯一拥有的结果，可先消费句柄或改用只能取走一次的 ticket。
- `spawnFuture` 成功返回时接管输入。作用域已关闭时会放弃输入并返回 stopped future。如果函数返回错误，调用方仍然拥有 sender。放弃 future 也会释放尚未交付的结果。

参见[所有权测试](../tests/ownership.zig)。

## Operation 的重置、析构与移动

每个 operation 只负责自己创建的执行状态。组合 operation 通过 `deinit_children` 声明自己持有的子 operation，框架先执行本地钩子，再按声明顺序处理子操作。自定义 sender 可以实现以下接口。

- `call` 用于带状态的业务回调。它接收绑定参数和上游成功值，并返回值、sender 或错误联合。
- `reset(self: *Self) void` 是可选的同步钩子，在下一轮启动前重置本地状态。
- `deinit` 用于同步释放 operation 自己持有的状态。它不应释放 receiver，也不应释放已经通过成功结果交给下游的对象。
- `deinitAsync(after)` 用于释放需要等待异步操作的状态。释放结束后必须调用一次 `after.run()`。
- `move(self: *Self) Self` 是 sender 和拥有型值的可选钩子。没有钩子时，手动移动会使源槽变为 `undefined`，可选值可清为 `null`。禁止对未初始化的源再调用 `deinit()`。

### 在 repeat 中复用 operation

`repeat()` 和 `repeatUntil()` 默认只连接一次。**每轮重置和最终清理相互独立**。框架在编译期检查 `Operation(R)` 返回的类型，按需调用钩子。

| operation 提供的钩子 | 下一轮 | 连接结束 |
|---|---|---|
| 都没有 | 直接 `start()` | 无本地清理 |
| 只有 `reset()` | `reset()` 后 `start()` | 无本地清理 |
| 只有 `deinit()` | 直接 `start()` | 调用一次 `deinit()` |
| 两者都有 | `reset()` 后 `start()` | 调用一次 `deinit()` |

异步清理 `deinitAsync(after)` 和兼容接口 `cleanup(after)` 遵循相同的最终清理时机。需要重置游标或释放本轮资源时，实现 `pub fn reset(self: *@This()) void`。准备工作需要异步等待时，实现 `pub fn reset(self: *@This(), after: ex.CleanupContinuation) void`，就绪后恰好调用一次 `after.run()`，之后不再访问 operation。循环会在重新启动前再次检查取消。重置钩子不能返回错误、启动下一轮或通知 receiver。

每次 `start()` 恰好以一次 `setValue(result)` 或 `setStopped()` 结束。发出信号前须解除本轮回调对存储的访问，发出后不再访问 `self`。循环持有 operation，等本轮结果已消费且子操作的 `start()` 已返回，再检查停止请求并准备下一轮。首次启动、循环结束或已观察到停止时都不调用 `reset()`。即使第一轮从未启动，已连接的 operation 仍需最终清理。

下面的 sender 返回两次 `false`，第三次返回 `true`。整个循环连接一次，启动三次，重置两次。

```zig
const Count = struct {
    pub const Values = ex.Values(.{bool});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.TypedReceiver(Values, R),
            round: usize = 1,
            output: Values = undefined,

            pub fn start(self: *@This()) void {
                self.receiver.setValueInto(&self.output, .{self.round == 3});
            }

            pub fn reset(self: *@This()) void {
                self.round += 1;
            }
        };
    }

    pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};

_ = try ex.asSender(Count{}).repeatUntil().syncWait(.{});
```

- `reset()` 仅重置本地状态，保留 receiver 和连接时建立的引用。框架先调用本地钩子，再按 `deinit_children` 的声明顺序递归重置固定子操作，包括元组中的各分支。条件分支可能在上一轮被跳过，钩子应允许已就绪的状态。
- 如果每轮和最终清理都只需释放同一份本地资源，可以写 `pub const reset = deinit;`。例如 [`acquirePermit()`](../src/sync/root.zig) 每轮都要归还未取走的许可。若 `deinit()` 还会释放连接期间必须保留的状态，应将每轮的释放逻辑单独写进 `reset()`。
- 如果自定义 operation 会覆盖子操作，作者应在 `reset` 内恢复子操作。可显式调用 `deinit`，异步工作完全相同时也可写 `pub const reset = deinitAsync;`。重置无法恢复已经移交的资源。已消费的 future、已完成所有权转移的发送操作在下次启动时会通知停止。每轮都需要新资源时请使用工厂。
- 复用会保留 operation 中的可变回调状态。需要跨重新连接保留的进度应放在调用方持有的存储中。参见[循环测试](../tests/repeat.zig)。

## 共享任务与作用域

- [`letAsyncScope`](scopes.zh-CN.md) 保持上游资源有效，直到所有子任务完成清理。取消等待 future 时，等待方可能先于后台任务返回。必须等作用域完成后才能回收后台任务使用的存储。
- `split(allocator)` 在第一个订阅启动时执行一次上游，并向各订阅者交付缓存结果。借用的 sender 启动前须有一个共享 owner 存活。额外 owner 通过 `clone()` 取得，每个 owner 调用一次 `deinit()`。任一订阅者都可以请求停止共享上游。
- 最后一个引用释放时清理上游。成功交付 I/O 交接槽的订阅会持有共享状态直到订阅清理。所有订阅只能取走同一资源一次。 `splitWithScheduler` 为上游提供启动调度器，该调度器须存活到上游清理。
- `SimpleCountingScope` 统计关联任务，`CountingScope` 同时支持协作式停止（遵循 P3149 + P3815）。`close()` 停止接纳新任务，`requestStop()` 请求取消，`join()` 等待关联任务收尾。挂起的 join 使用环境中的启动调度器。环境缺少调度器时，`syncWait` 会提供一个。
- `spawn(sender, scope.getToken(), env)` 启动独立拥有的任务。提供分配器，并在 spawn 前处理子任务的错误与成功值。
- `spawnFuture(sender, scope.getToken(), env)` 立即在作用域内启动后台任务，并返回可直接组合的值所有权一次性 sender 来观测结果（支持 `move()` 移交所有权，以及未消费时通过 `deinit()` 取消并放弃）。
- `associate(sender, scope.getToken())` 立即建立作用域关联，同一个 operation 在各轮之间保留该关联，最终清理时释放。用 `move()` 移交所有权，放弃未连接的 sender 时调用 `deinit()`。内层 sender 不持有连接前资源时才允许克隆，可用 `ex.meta.isCloneable(S)` 检查。自定义 scope token 与 association 由 `meta.isScopeToken` 和 `meta.isScopeAssociation` 在编译期校验。

参见[计数作用域示例与测试](../tests/counting_scope.zig)、[共享任务测试](../tests/shared.zig)和[公开接口](../src/root.zig)。

## I/O 资源交接

普通场景优先使用资源拥有型 sender（`fs.open`、`fs.openDir`、`pipe.open`、`pc.listen`、`pc.initiate`、`listener.accept`、`sync.channel`）：它们在值通道交付标记了 `borrowed_result` 的借用视图，并在 `.retire()` 或外层清理时异步关闭，编译期禁止视图逃逸出 `syncWait` 或 `retire`。独立取得的资源可以作为交接槽留给下游取用。

`fs.openFile` 等显式获取接口通过值结果传递所有权。需要自定义交接时可在值上提供 `move()`。 `syncWait` 在编译期检查返回值是否还含有 I/O 交接槽。这个示例中的 owner 在 `syncWait` 返回后仍然存活。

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

对于延后完成的 I/O，在提交请求前注册取消，在发出终止信号前注销。如果 sender 在完成后仍持有资源，用 `deinit()` 同步释放，或用 `deinitAsync(after)` 在释放后调用一次 `after.run()`。参见 [I/O sender](../src/io/sender.zig)和[清理辅助函数](../src/execution/cleanup.zig)。

### 可选的完成行为查询

普通 sender 无需声明行为。编译期查询 `ex.meta.getCompletionBehaviour(S, E)` 返回 `ex.CompletionBehaviour`，其中 `S` 是 sender 类型，`E` 是接收者的环境类型。默认值为 `.{ .timing = .unknown, .affinity = .unknown, .topology = .static }`。时机和亲和性保证必须覆盖成功、错误和停止三条路径。

| 字段 | 取值 | 含义 |
|---|---|---|
| `timing` | `.synchronous` | 完成先于 `start()` 返回，允许工作线程交付后由调用线程执行 `join()`。 |
| | `.asynchronous` | 调用线程在 `start()` 返回前不会交付，其他线程仍可能提前交付。 |
| | `.deferred` | 所有线程都要等 `start()` 返回后才能交付。 |
| `affinity` | `.same_thread` | 在调用 `start()` 的线程上交付。 |
| | `.same_context` | 在启动时的执行上下文中交付，可以换工作线程。 |
| `topology` | `.static` | 本层子操作的布局固定。串行的 `sequence` 和并发的 `whenAll` 都属于这一类。 |
| | `.dynamic` | 本层在运行时增减子任务，例如 `letAsyncScope` 中的 `spawn`。 |

时机沿用 [P3206R0 §3.1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3206r0.pdf#page=4) 的同步和异步含义。`.deferred` 与独立的亲和性、拓扑字段是 zigexec 的扩展。若排队失败时会当场报错，就不能仅凭正常路径排队声明异步。对时机或亲和性没有把握时，保留对应的 `.unknown`。

上面的 `Number` 可以声明 `pub const completion_behaviour: ex.CompletionBehaviour = .inline_completion;`，等价于 `.{ .timing = .synchronous, .affinity = .same_thread }`。行为依赖环境时可实现 `pub fn getCompletionBehaviour(comptime E: type) ex.CompletionBehaviour`。当 `E == void` 时，只返回对所有环境成立的保证。查询结果是结构体，判断内联用 `info.isInline()`，单独判断时机用 `info.timing`。

- `then` 直接转发三个字段。`startsOn` 合并调度步骤和子任务的保证。`sequence`、`letValue` 还要考虑中途清理是否会挂起。运行时调用工厂本身不会改变拓扑。
- `repeat` 可以在同步完成且清理不会挂起时省去线程交接。`.affine()` 在保证内联或 `.same_context` 时省去返回调度。单独的 `.same_thread` 允许延迟交付，不能保证仍处于原执行上下文。
- 拓扑按层判断。动态服务器作用域中的每个连接都能运行独立的静态循环。`whenAll` 在父层只订阅一次，子分支在自己的取消域里分别响应停止。
- 对允许停止、可能挂起的静态循环，`repeat` 在首次使用取消槽时才注册父回调。`StopCallback.initIn(env, context, callback)` 在槽被占用时独立注册，返回 `false` 表示槽已经停止，调用方应跳过提交或转发停止。注册成功后在交付前调用 `deinit()`。切换停止源时用 `env.withStopToken(...)`，它会清除旧槽。普通 `StopCallback.init(token, ...)` 仍可直接使用。
