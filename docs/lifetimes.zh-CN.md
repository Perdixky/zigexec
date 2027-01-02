# 执行与所有权

[English](lifetimes.md) · **简体中文** · [文档目录](README.zh-CN.md)

先分清三种生命周期。**Sender** 描述工作，**operation** 保存连接后的执行状态，**receiver** 在成功时可能接管结果。发出停止请求后，仍要等待清理完成。

## 环境与取消

无需额外环境的任务可用 `syncWait(.{})`。依赖执行环境进行分配时，传入 `.{ .allocator = allocator }`。操作可用 `readEnv()` 或 `readAllocator()` 查询环境。 `IoUring.init`、`split` 等入口接收各自的分配器，分配器须存活到相关资源释放。

`syncWait(.{})` 用调用线程驱动的 `RunLoop.Scheduler` 作为启动调度器。可直接传 `.{ .start_scheduler = scheduler }`，无需包装。自定义接收者可返回 `ex.protocol.environment.Environment(Token, Scheduler)`，泛型代码用 `ex.protocol.environment.StartSchedulerOf(ex.protocol.receiver.EnvOf(R))` 查询具体类型。更换停止令牌会保留调度器类型。需要固定的运行时表示时，可用 `ex.protocol.environment.Env`、`ex.protocol.environment.UnstoppableEnv` 和 `ex.StartScheduler.init(...)`。`readEnv()` 返回 `ex.protocol.environment.Env` 快照，调度器的底层对象仍由原调用方管理。

返回调度把任务提交给捕获的调度器。若明确传入 `InlineScheduler`，任务会在发起这次提交的线程执行。若返回调度器已关闭，错误也在提交线程交付。不要仅凭调度器的类型断言回到了原线程或原执行上下文。

取消时，把 `StopSource` 放在稳定地址，将 token 放进环境或传给 `withStopToken`，再调用 `requestStop()`。停止是协作式的。数据和 operation 存储必须保留到完成与清理结束。等待停止请求和回调都退出后，再销毁 source。

停止回调可能在注册过程中同步执行，也可能由请求停止的线程执行。注销时会等其他线程上的回调退出。自定义 receiver 确定无需取消时，可用 `UnstoppableEnv` 省去停止回调存储。

## Operation 的稳定地址

自定义 sender 声明 `Values`、`Operation(R)` 和 `connectInto(out, receiver)`。`ex.protocol.sender.isSender(S)` 检查声明和签名，`ex.protocol.operation.OperationOf(S, R)` 在指定 receiver 后检查具体 operation。Receiver 提供 `getEnv()` 和 `setValue(self, result: Errors!Values) void`。成功和失败都通过 `setValue` 交付。只有会发出停止通知的路径才要求 `setStopped(self) void`。

```zig
const Receiver = struct {
    const Values = ex.Values(.{i32});
    outcome: ?(error{Invalid}!i32) = null,

    pub fn getEnv(_: *@This()) ex.protocol.environment.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(self: *@This(), result: error{Invalid}!Values) void {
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

在 operation 中使用 `ex.execution.receiver.Receiver(Values, R)`。成功时调用 `self.receiver.setValue(.{value})`，失败时调用 `self.receiver.setValue(error.Invalid)`。已有 `Errors!Values` 时直接调用 `self.receiver.setValue(result)`。透明转发的 receiver 可用 `result: anytype` 保留本次交付的错误集。

手动连接要求可变的 sender。将 operation 连接到最终地址，再调用 `start()`。

```zig
var sender = ex.just(@as(i32, 42));
var receiver = Receiver{};
var operation: ex.execution.connect.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
ex.execution.connect.connectInto(&operation, &sender, &receiver);
operation.start();
ex.execution.cleanup.cleanupOperation(&operation);
```

`ex.execution.connect.connectInto` 拒绝按值传入 sender 或传入 `*const S`。上例在连接时就把 sender 移入 operation。使用 `ex.execution.sender.asSender` 包装后，直接调用 `sender.connectInto(&child, receiver)` 也会消费原变量。自定义实现仍然声明 `pub fn connectInto(self: Self, out: anytype, receiver: anytype) void`，此时 `self` 已经接管所有权。

- 若 sender 实现了 `pub fn move(self: *Self) Self`，连接时调用一次。需要保留 `defer sender.deinit()` 时，钩子应让原变量进入可安全清理的空状态。`associate` 和 `spawnFuture` 都这样做。
- 没有钩子时，框架取走整个值并将源置为 `undefined`。重新赋值前，禁止读取、再次连接或清理该变量。Zig 不会静态阻止这些操作，也不会使先前的副本失效。需要第二个连接时重新构造 sender，或在移动前调用该类型提供的 `clone()`。
- `then`、`syncWait`、`spawn` 等按值入口仍可直接接收临时表达式。它们无法清空调用方的变量。已有具名资源的 sender 可用 `sender.move().syncWait(.{})` 显式移交。对于可能在连接前失败的 `spawn`，应保留调用方的失败清理，成功后才放弃所有权。

成功元组按值交付。新建的值可直接传给 receiver。若 operation 的 `deinit()` 会释放 `self.pending` 中的句柄，交付前应先清空该字段。按值传参不会自动修改原字段。

```zig
const handle = self.pending.?;
self.pending = null;
self.receiver.setValue(.{handle});
```

若资源已经存放在元组中，可以用 `self.receiver.setValue(ex.execution.ownership.moveValue(&self.output))` 移交。自定义 `move()` 应让原句柄处于可安全清理的状态。没有钩子时，清理逻辑必须跳过已移出且变为 `undefined` 的字段。参见[源字段清理测试](../tests/ownership.zig)。

在最终地址连接 operation。每轮启动只能发送一次终止信号。调用 `setValue` 或 `setStopped` 后，发送方的 `start()`、`defer` 和本轮回调都不能再访问 `self`。receiver 可能在 `start()` 返回前完成清理并销毁 operation。发布工作后如果另一个线程能立即完成，发布前就要把后续需要的独立数据取到局部变量中。持有方仍可按协议执行 `reset()` 或 `deinit()`，清理钩子可以查询原 receiver 的环境。

处理大块数据时，可以在返回错误联合的辅助函数中用 `try self.receiver.getEnv().getAllocator()` 取得分配器，在堆上分配缓冲区。通过元组传递包含 slice、分配器和 `deinit` 的小型句柄。普通 slice 只借用底层存储。框架不会根据元组大小自动分配内存。参见[缓冲区移交测试](../tests/lifetime.zig)。

在 debug 和 safe 模式下，`std.safety.Pinned` 检查连接地址，`std.safety.ConfigurableState` 检查生命周期顺序。每个 `Connection` 最多启动一次。只能清理未启动或已完成的连接。组合器用 `ex.protocol.operation.ChildOf(S, R)` 和 `ex.execution.receiver.connectChild` 分别检查各个子操作。提前完成、重复完成、运行中重置或清理、清理后启动，以及完成后从原执行路径调用 `getEnv()` 都会触发诊断。`repeat` 可以在上一轮完成后重新启动子操作。

[io_uring 驱动](io_uring.zh-CN.md) 也在 debug 和 safe 模式下检查地址。传递 `IoUring.init` 返回的指针，避免复制 context 本身。直接使用 `IoUring.Request` 时，从首次调用 `submit` 或 `cancel` 到驱动将请求交给完成回调，必须保持请求地址稳定。`ProvidedBufferPool` 从首次传给 `preferReceivePool` 或用于 `RecvLoop.run` 起，`io.Worker` 从首次传给 `job` 或 `detachedJob` 起，都要保持地址稳定直到 `deinit`。

这些检查依赖仍然有效的存储，无法拦截直接读写字段、追踪所有指针或替代线程同步。直接调用底层实现时，调用方需自行保证顺序。安全构建还会检查已移动的缓冲区句柄和指向待回收操作存储的结果。运行 `zig build test-safety` 可验证这些诊断。

手动管理 connection 时，在消费结果后调用一次 `ex.execution.cleanup.cleanupOperation(&operation)`。没有清理钩子或钩子同步完成时，结果为 `void`。如果 `ex.execution.cleanup.DeinitResult(@TypeOf(operation)) != void`，结果是惰性 sender。把它接入流水线，或在允许阻塞的位置执行 `_ = try ex.execution.cleanup.cleanupOperation(&operation).syncWait(.{});`。已知 connection 提供清理钩子时，也可以直接调用 `operation.deinit()`。清理完成前，connection 和原 receiver 必须保持存活且地址稳定。普通的 `syncWait` 会先取走成功结果，再驱动调用线程的 RunLoop 直到清理结束。指针与 slice 仍指向原存储。

放弃未连接的 sender 时调用一次 `ex.execution.cleanup.discardSender(&sender)`。调用 `connectInto` 后，资源由 operation 持有，即使没有启动也要清理。最终回调可能立即销毁 operation。

用 `ex.execution.cleanup.cleanupOperations(.{ &a, &b })` 按顺序清理多个 operation。所有步骤都同步时，函数直接完成并返回 `void`。只要有一个步骤返回 sender，整个序列都会推迟到启动时执行。清理 sender 的 operation 管理中间状态。以下示例假设至少有一个步骤返回 sender。

```zig
const cleanup = ex.execution.cleanup.cleanupOperations(.{ &a, &b });
_ = try cleanup.syncWait(.{});
```

## 成功值的唯一所有权

`ex.protocol.ownership.containsOwned(T)` 递归检查元组、结构体、数组、可选值、错误联合和联合中的唯一资源。普通结果类型提供 `move(*T) T` 或 `deinit(*T) void` 即可自动识别。允许跨通道移交的句柄还要声明 `pub const channel_owned = true;`。指针只借用所指对象。联合应带标签，以便清理当前生效的字段。

- 将句柄交给 `just` 会生成一次性 sender。推荐用 `ex.justMove(&handle)` 同时清空原句柄。放弃 sender 或清理未启动的 operation 都会释放它。
- 成功时，receiver 按值接管整个元组及其中的句柄。`then` 回调和 `letValue` 工厂接收句柄后，应将其继续移交或释放，出错时也要处理。`bulk` 每轮只借用输入，成功后由最终 receiver 接管。
- `whenAll` 出错或停止时会释放已经成功的分支所交付的句柄。`whenAny` 和超时组合会释放落败分支的句柄。如果取消使获胜结果无法交付，也会释放该结果。`split` 拒绝共享唯一拥有的结果，可先消费句柄或改用只能取走一次的 ticket。
- `spawnFuture` 成功返回时接管输入。作用域已关闭时会放弃输入并返回 stopped future。如果函数返回错误，调用方仍然拥有 sender。放弃 future 也会释放尚未交付的结果。

参见[所有权测试](../tests/ownership.zig)。

## Operation 的重置、析构与移动

每个 operation 负责自己的状态和持有的子操作。自定义 sender 可以实现以下接口。

- `call` 用于带状态的业务回调。它接收绑定参数和上游成功值，并返回值、sender 或错误联合。
- `reset(self: *Self)` 在下一轮启动前重置自己和所持有的子操作，返回 `void` 或空值 sender。
- 已连接的 operation 用 `deinit(self: *Self)` 释放自己仍持有的状态，返回 `void` 或空值 sender。不要释放 receiver 或已交给下游的对象。
- 未连接的 sender 和拥有型值仍使用同步的 `deinit(self: *Self) void`。
- `move(self: *Self) Self` 是 sender 和拥有型值的可选钩子。没有钩子时，手动移动会使源槽变为 `undefined`，可选值可清为 `null`。禁止对未初始化的源再调用 `deinit()`。

直接按值转发 `result` 不会调用移动钩子。若 receiver 需要丢弃已成功交付的资源，将元组存入可变局部变量，再调用 `ex.execution.ownership.discardOwned(&values)`。

### 生命周期 sender

两个钩子都只接收 `*Self`。同步执行完毕时返回 `void`，也可以返回 `Values = ex.Values(.{})` 的 sender。框架负责连接和启动它，等它自己的 operation 清理完成后再继续。它继承 receiver 的分配器和调度器，停止令牌替换为 `NeverStopToken`。可能失败的 sender 需要先用 `uponError` 或 `letError` 处理错误，否则无法通过编译。显式交付 stopped 会触发 panic，如有可能请在 sender 内部恢复。

例如，operation 可以返回一个在 trampoline 任务中释放缓冲区的 sender。

```zig
pub fn deinit(self: *Op) ex.TrampolineScheduler.Schedule.Then(release, .{*Op}) {
    return (ex.TrampolineScheduler{}).schedule().then(release, .{self});
}

fn release(self: *Op) void {
    self.buffer.release();
}
```

无需重置或清理时，直接省略对应的方法。泛型 operation 可以用 `pub const deinit = if (owns_value) release else null;` 按类型启用钩子，`reset` 同理。此时 `@hasDecl` 只能判断名称是否存在。用 `ex.protocol.operation.hasReset(Op)` 和 `ex.protocol.operation.hasDeinit(Op)` 判断实际是否有工作。连接单独记录启动和完成状态，子操作的重置钩子只负责下一轮所需的准备工作。

`ex.execution.cleanup.ResetResult(Op)` 和 `ex.execution.cleanup.DeinitResult(Op)` 给出辅助函数的返回类型。没有钩子和同步钩子都得到 `void`，其余情况得到 sender。sender 也可以内联完成。`repeat` 用同一个 union 存放重置和最终清理的 operation。纯同步钩子无需 sender 存储。

### 组合子操作

父操作在自己的钩子中选择要处理的子操作和执行顺序。单个子操作可直接返回 `ex.execution.cleanup.resetOperation(&self.child)` 或 `ex.execution.cleanup.cleanupOperation(&self.child)`，相应的返回类型是 `ex.execution.cleanup.ResetResult(Child)` 和 `ex.execution.cleanup.DeinitResult(Child)`。这里的 `Child` 是已连接的 operation 类型。

多个子操作可以分别指定重置和清理顺序。下面的父操作正序重置、逆序清理。

```zig
const Parts = @Tuple(&.{ *Child, *Child });

pub fn reset(self: *Op) ex.execution.cleanup.ResetAllResult(Parts) {
    return ex.execution.cleanup.resetOperations(.{ &self.first, &self.second });
}

pub fn deinit(self: *Op) ex.execution.cleanup.DeinitAllResult(Parts) {
    return ex.execution.cleanup.cleanupOperations(.{ &self.second, &self.first });
}
```

也可以传入指向整个元组的指针，例如 `ex.execution.cleanup.cleanupOperations(&self.children)` 的返回类型是 `ex.execution.cleanup.DeinitAllResult(*Children)`，其中 `Children` 是该元组的类型。只要有一步返回 sender，整个序列就会延迟到启动时执行。每一步都要等钩子 sender 及其自身清理完成，才进入下一步。对于 union，只处理当前生效的成员。

独立节点可以直接传给 `ex.execution.cleanup.cleanupOperation`，其钩子使用空的 `UnstoppableEnv`。参见[生命周期测试](../tests/lifecycle_senders.zig)和[资源管理实现](../src/io/resource/scoped.zig)。

### 在 repeat 中复用 operation

`repeat()` 和 `repeatUntil()` 默认只连接一次。**每轮重置和最终清理相互独立**。框架在编译期检查 `Operation(R)` 返回的类型，按需调用钩子。

| operation 提供的钩子 | 下一轮 | 连接结束 |
|---|---|---|
| 都没有 | 直接 `start()` | 无本地清理 |
| 只有 `reset()` | `reset()` 后 `start()` | 无本地清理 |
| 只有 `deinit()` | 直接 `start()` | 调用一次 `deinit()` |
| 两者都有 | `reset()` 后 `start()` | 调用一次 `deinit()` |

重置钩子可以重置游标或释放本轮资源。它返回 sender 时，循环等该 sender 完成并清理后，再次检查取消。启动下一轮和通知外层 receiver 都由循环负责。

每次 `start()` 恰好以一次 `setValue(result)` 或 `setStopped()` 结束。发出信号前须解除本轮回调对存储的访问，发出后不再访问 `self`。循环持有 operation，等本轮结果已消费且子操作的 `start()` 已返回，再检查停止请求并准备下一轮。首次启动、循环结束或已观察到停止时都不调用 `reset()`。即使第一轮从未启动，已连接的 operation 仍需最终清理。

下面的 sender 返回两次 `false`，第三次返回 `true`。整个循环连接一次，启动三次，重置两次。

```zig
const Count = struct {
    pub const Values = ex.Values(.{bool});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            round: usize = 1,

            pub fn start(self: *@This()) void {
                self.receiver.setValue(.{self.round == 3});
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

_ = try ex.execution.sender.asSender(Count{}).repeatUntil().syncWait(.{});
```

- 重置时保留 receiver 和连接时建立的引用。在父操作的 `reset()` 中显式重置需要复用的子操作。条件分支可能在上一轮被跳过，钩子应允许已就绪的状态。
- 若重置与最终清理完全相同，可写 `pub const reset = deinit;`。如果最终清理会释放连接期间需要的状态，就单独实现 `reset()`。
- 如果自定义 operation 会覆盖子操作，作者应在 `reset` 内恢复子操作。重置无法恢复已经移交的资源。已消费的 future、已完成所有权转移的发送操作在下次启动时会通知停止。每轮都需要新资源时请使用工厂。
- 复用会保留 operation 中的可变回调状态。需要跨重新连接保留的进度应放在调用方持有的存储中。参见[循环测试](../tests/repeat.zig)。

## 共享任务与作用域

- [`letAsyncScope`](scopes.zh-CN.md) 等待所有子任务清理完毕。作用域令牌只能在回调和回调启动的任务中使用。共享同一资源的任务全部退出后再释放资源。
- `split(allocator)` 在第一个订阅启动时执行一次上游，并向各订阅者交付缓存结果。借用的 sender 启动前须有一个共享 owner 存活。额外 owner 通过 `clone()` 取得，每个 owner 调用一次 `deinit()`。任一订阅者都可以请求停止共享上游。
- `split` 在发布缓存前清理上游操作。唯一句柄不能共享。传给 `splitWithScheduler` 的调度器须存活到上游清理结束。
- `SimpleCountingScope` 统计关联任务，`CountingScope` 同时支持协作式停止（遵循 P3149 + P3815）。`close()` 停止接纳新任务，`requestStop()` 请求取消，`join()` 等待关联任务收尾。挂起的 join 使用环境中的启动调度器。环境缺少调度器时，`syncWait` 会提供一个。
- `spawn(sender, scope.getToken(), env)` 启动独立拥有的任务。提供分配器，并在 spawn 前处理子任务的错误与成功值。
- `spawnFuture(sender, scope.getToken(), env)` 立即在作用域内启动后台任务，并返回可直接组合的值所有权一次性 sender 来观测结果（支持 `move()` 移交所有权，以及未消费时通过 `deinit()` 取消并放弃）。
- `associate(sender, scope.getToken())` 立即建立作用域关联，同一个 operation 在各轮之间保留该关联，最终清理时释放。用 `move()` 移交所有权，放弃未连接的 sender 时调用 `deinit()`。内层 sender 不持有连接前资源时才允许克隆，可用 `ex.protocol.sender.isCloneable(S)` 检查。自定义 scope token 与 association 由 `ex.protocol.scope.isScopeToken` 和 `ex.protocol.scope.isScopeAssociation` 在编译期校验。

参见[计数作用域示例与测试](../tests/counting_scope.zig)、[共享任务测试](../tests/shared.zig)和[公开接口](../src/root.zig)。

## I/O 资源交接

`fs.open`、`fs.openDir`、`pipe.open`、`pc.listen`、`pc.initiate` 和 `listener.accept` 用环境分配器创建地址稳定的资源对象。可移动句柄携带指针和分配器，可通过 `retire` 或 `syncWait` 交付。分配器须存活到最后一次释放。大缓冲区可参考 `OwnedReceive`，把视图和底层分配的所有权一起移交。

在 `letValue` 中接管句柄。同步消费时可以用 `defer` 释放。若返回的 sender 仍要访问该资源，把句柄移进回调的稳定字段，再显式返回 `ex.execution.cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{})`。这里的 `work` 是已经构造好的 sender。清理时先等它收尾，再执行指定的关闭操作，失败或停止也一样。如果工厂在返回前就出错，用 `errdefer` 清理尚未移交的资源。

`onDeinit` 是 zigexec 的扩展。它保存指针，不接管指针指向的存储。操作连接后，即使未启动也会在清理时执行指定动作。丢弃未连接的 sender 不会调用该动作。每个连接只在最终清理时执行一次。要逐轮执行，请在每轮 `letValue` 工厂中创建它。参见[文件示例](files.zh-CN.md)。

`fs.openFile` 直接移交小型描述符票据。调用方可以在 `syncWait` 返回后再把描述符交给地址稳定的 owner。

```zig
const C = *ex.IoUring;
const File = ex.fs.File(C);
var owner: File = .{};
const open = ex.fs.openFile(ctx, ex.fs.cwd, "/dev/null", .{});
var ticket = ((try open.syncWait(.{})) orelse return)[0];
defer ticket.deinit();
try ticket.take(&owner);
const close: File.Close = owner.close();
_ = try close.syncWait(.{});
```

`owner.view()` 借用打开的句柄。 `owner.close()` 返回一个 sender，运行后会停止接纳借用、请求取消在途请求，并在它们收尾后关闭描述符。复用 owner 存储前先等关闭完成。要交还裸 fd，可在借用全部收尾后调用 `owner.release()`。

## 选择生命周期边界

| 场景 | 边界 |
|---|---|
| 等待一个普通结果 | `syncWait` |
| 访问 chunk 或目录条目 | 当前 handler 完成且清理结束 |
| 将描述符交给常规代码 | 从票据取出描述符，存入地址稳定的 owner |
| 生产任务运行时启动独立子任务 | 显式计数作用域及 join |
| 释放自定义任务的存储 | 收到终止信号并完成 operation 清理 |

参见[跨调度器移交测试](../tests/lifetime.zig)与[异步 I/O 句柄清理测试](../tests/async_io.zig)。

## 实现自定义 sender

这个 sender 在启动时交付结果。通知 receiver 是对 operation 的最后一次访问。

```zig
const Number = struct {
    value: i64,
    pub const Values = ex.Values(.{i64});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            value: i64,

            pub fn start(self: *@This()) void {
                self.receiver.setValue(.{self.value});
            }
        };
    }

    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver), .value = self.value };
    }
};

const result = (try ex.execution.sender.asSender(Number{ .value = 7 }).syncWait(.{})).?;
```

对于延后完成的 I/O，在提交请求前注册取消，在发出终止信号前注销。如果 sender 在完成后仍持有资源，可在 `deinit()` 里同步释放，或从该钩子返回负责释放的 sender。参见 [I/O sender](../src/io/sender.zig)和[清理辅助函数](../src/execution/cleanup.zig)。

### 完成时机、亲和性与拓扑

下文用 `const behavior = ex.protocol.completion_behavior;` 引入完成行为模块。

三个编译期查询可以单独使用。传入 sender 类型 `S` 和接收者的环境类型 `E`。传入 `void` 时，查询只返回在所有环境中都成立的保证。sender 用可选的 `CompletionBehavior` 结构体命名空间声明完成行为。省略整个命名空间或其中任一项时，查询使用相应的默认值。

| 查询 | 返回类型 | 默认值 | `CompletionBehavior` 中的声明 |
|---|---|---|---|
| `behavior.timing(S, E)` | `behavior.Timing` | `.unknown` | `timing` |
| `behavior.affinity(S, E)` | `behavior.Affinity` | `.unknown` | `affinity` |
| `behavior.topology(S, E)` | `behavior.Topology` | `.static` | `topology` |

`timing(S, E)` 和 `affinity(S, E)` 返回所有可达通道共有的保证。`behavior.ChannelOf(S, E, .err)` 只查错误路径，返回含 `reachable`、`timing`、`affinity` 的编译期命名空间。另两个通道是 `.value` 和 `.stopped`。拓扑描述整个操作。

| 属性 | 取值 | 含义 |
|---|---|---|
| `timing` | `.synchronous` | 完成先于 `start()` 返回，允许工作线程交付后由调用线程执行 `join()`。 |
| | `.asynchronous` | 调用线程在 `start()` 返回前不会交付，其他线程仍可能提前交付。 |
| | `.deferred` | 所有线程都要等 `start()` 返回后才能交付。 |
| `affinity` | `.same_thread` | 在调用 `start()` 的线程上交付。 |
| | `.same_context` | 在启动时的执行上下文中交付，可以换工作线程。 |
| `topology` | `.static` | 本层子操作的布局固定。串行的 `sequence` 和并发的 `whenAll` 都属于这一类。 |
| | `.dynamic` | 本层在运行时增减子任务，例如 `letAsyncScope` 中的 `spawn`。 |

时机沿用 [P3206R0 §3.1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3206r0.pdf#page=4) 的同步和异步含义。`.deferred` 与独立的亲和性、拓扑查询是 zigexec 的扩展。若排队失败时会当场报错，就不能仅凭正常路径排队声明异步。对时机或亲和性没有把握时，保留对应的 `.unknown`。

上面的 `Number` 可以只声明两项固定保证。拓扑沿用默认值。

```zig
pub const CompletionBehavior = struct {
    pub const timing: behavior.Timing = .synchronous;
    pub const affinity: behavior.Affinity = .same_thread;
};
```

每个通道按属性继承公共声明。下面的调度操作在提交失败时直接报错，任务入队后才检查停止令牌。

```zig
pub const CompletionBehavior = struct {
    pub const timing: behavior.Timing = .asynchronous;
    pub const err = struct {
        pub const timing: behavior.Timing = .synchronous;
        pub const affinity: behavior.Affinity = .same_thread;
    };
    pub const stopped = struct {
        pub fn reachable(comptime E: type) bool {
            return E == void or @FieldType(E, "stop_token") != ex.protocol.stop_token.NeverStopToken;
        }
    };
};
```

这里成功路径是 `.asynchronous`，错误路径是 `.synchronous`，整体时机仍为 `.unknown`。省略某个通道表示它可能发生。只有确定所有合法执行都不会走该通道，才写 `pub const err = .never;` 等声明。查询用 `!behavior.ChannelOf(S, E, .err).reachable` 判断不可达。错误的不可达声明可能导致删除必要的同步或错误存储。

透明转发的组合器可以写 `pub const CompletionBehavior = behavior.CompletionBehaviorOf(S);`。查询只会求值所需的声明及其依赖，转发命名空间时不会提前计算所有属性。

`behavior.isInline(S, E)` 要求同步完成且交付线程与启动线程相同。`behavior.preservesContext(S, E)` 在内联完成或明确保证 `.same_context` 时成立。

- 可失败的 `then` 将上游错误与成功回调抛出的错误合并。`letValue`、`letError`、`letStopped` 只在相应通道启动后继。`sequence` 在失败或停止时提前退出，清理可能改变交付线程。
- `startsOn` 在调度成功后启动输入。`continuesOn` 对所有通道应用目标调度器的规则，提交失败或停止会替换上游结果。使用 `InlineScheduler` 时，receiver 检查取消后直接转发。其他同步调度器仍会执行，也可能拒绝提交。只有调度可能跨越本次 `start()` 调用时，operation 才需要保存结果。`variantSender` 逐通道合并备选项。
- `retire` 在清理后转发。只有 `deinit()` 返回 sender 时，才需要在 operation 中暂存结果。文件和套接字的 guard 还可能需要等并发取消回调结束后才能释放借用。
- `withStopToken` 无需合并令牌时直接转发。合并两个不同的停止源时，若子操作保证同步完成，两个回调和结果只在 `start()` 调用期间存在，注销回调后再交付。若子操作可能在 `start()` 返回后完成，operation 需要为合并路径预留空间。
- 使用 `sequenced` 时，`bulkChunked` 和 `bulkUnchunked` 在一次调用中借用输入。空区间直接转发，非空区间在开始前检查一次取消。普通 `bulk` 则在每次迭代前检查。
- `whenAll` 在只有一个分支可能报错时直接写入错误。多个分支可能报错时，只有能并发报错才需要原子抢占首错。成功结果为空元组且停止回调不会并发时，只需一个停止标记。停止不可达时连标记也可以省去。`whenAny` 由第一个完成的分支决定结果，仍要等其他分支收尾。
- 两者只为可能晚于 `start()` 返回才完成的分支计数。若这些分支都保证 `.same_thread` 且父令牌不可停止，就可以用普通计数。否则父取消回调或另一个线程上的分支可能释放最后一个引用。选择结果和等待所有分支完成分别判断。
- `repeat` 和 `repeatUntil` 只有成功才可能进入下一轮。当 `value` 为 `.asynchronous` 或 `.deferred`，且 `reset()` 缺省或返回 `void` 时，循环直接启动下一轮，省去 trampoline。提交失败可以同步结束循环。`reset()` 返回 sender 时可能内联完成，循环保留 trampoline 以限制栈深度。
- 工作线程可能在 `start()` 返回前交付异步结果。此时由启动线程等 `start()` 返回后推进循环。所有可达通道都保证 `.deferred` 或整体保证 `.asynchronous` 加 `.same_thread` 时，回调可以直接接手。同步子项只在最终清理可能挂起时需要交接。
- `syncWait` 在交付保证 `.same_thread` 时可省去对清理任务提交结束的等待，仍会驱动其私有循环。`.affine()` 在保证内联或 `.same_context` 时省去返回调度。单独的 `.same_thread` 允许延迟交付，不能保证仍处于原执行上下文。
- 拓扑按层判断。动态服务器作用域中的每个连接都能运行独立的静态循环。`whenAll` 在父层只订阅一次，子分支在自己的取消域里分别响应停止。
- 对允许停止、可能挂起的静态循环，`repeat` 在首次使用取消槽时才注册父回调。`StopCallback.initIn(env, context, callback)` 在槽被占用时独立注册，返回 `false` 表示槽已经停止，调用方应跳过提交或转发停止。注册成功后在交付前调用 `deinit()`。切换停止源时用 `env.withStopToken(...)`，它会清除旧槽。普通 `StopCallback.init(token, ...)` 仍可直接使用。
