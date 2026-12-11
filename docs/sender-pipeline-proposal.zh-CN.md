# 提案：用普通 sender 承载数据管道，移除 sequence sender

本文记录已实施的设计及验收条件。适用仓库为 zigexec，盘点基线为 `bb287f8` 与起草时的工作树。接口用法见[数据流水线指南](pipelines.zh-CN.md)。

## 决议

引入 **`ex.sender(source, pipe, sink)`**。构造函数返回惰性的普通 sender。每次启动可以处理零到多项数据，对外按既有 sender 协议完成一次。成功值由 sink 决定，例如 echo 成功时返回空值，数据库写入可以返回一份报告。构造和连接阶段都不启动 I/O。

移除公开的 `ex.seq`、sequence sender 的订阅协议，以及普通 sender 上的序列专用方法。迁移完成后，连续收包、目录枚举、周期 tick 和单次操作都通过普通 sender 接入执行层。这个变更破坏旧 API 兼容性。删除清单和行为验收共同决定何时可以发布。

## 从 echo 看两条独立的轴

最小的 echo 只需描述消息从哪来、怎样变换、写到哪里。

```zig
return ex.sender(conn.messages(.{}), pipe.map(payloadOf), conn.messageSink());
```

`payloadOf` 同步取出消息的 payload。写完当前消息并结束借用后，驱动才交付下一条。消息端点保留 byte-stream 和 length-prefixed 模式原有的解码、编码与短写处理。一个空 payload 仍然可以是一条完整消息。

如果要求“上一条还在写，下一条就可以读”，让两条普通 sender 共享一个有界队列。下面是**单个会话的作用域内**的构造表达式。示例中的 `q` 由该次会话持有，容量为 64 条完整消息。

```zig
const read  = ex.sender(conn.messagesOwned(.{}), pipe.identity(), q.writer());
const write = ex.sender(q.reader(), pipe.map(payloadOf), conn.messageSink());
return ex.whenAll(.{ read, write });
```

两条循环按各自的进度运行。消息 A 成功入队后，读端就可以继续读 B，写端仍可持有 A。队列满时入队操作挂起。容量 64 约束排队的条数，两端的在途项以及内核已接收的数据还要分别计入内存预算。每次启动独立创建队列，连接 owner 和队列的生命周期覆盖两个子操作及其清理。外层继续用 `net.serve` 控制会话数量、取消与等待会话退出。

改成每 32 条一批只需换 pipe。允许读写独立推进只需换执行层的组合。两种改动可以独立采用。

## 三个参数的契约

| 参数 | 作者负责什么 | 示例 |
|---|---|---|
| Source | 按需交付有类型的数据，区分 EOF、错误与取消，说明交付物的所有权。 | 借用消息、可转移所有权的消息、目录项、周期 tick、队列读端 |
| Pipe | 同步消费输入，产生零到多个输出。在每次启动独立的状态中保存解码游标或未满的批次。相同输入及初始状态可以直接在内存中测试。 | `identity`、`map`、`filter`、`chunk`、解帧、按项数截断 |
| Sink | 接受有序的输出。写 socket、写数据库或等待队列空位都可以返回普通 sender。在正常结束时结算最终结果。 | 消息写端、队列写端、丢弃、计数 |

**扩展规则。** `source.feed(consumer)` 构造普通 sender。`ex.sender` 创建的 consumer 把纯 pipe 与 sink 接起来，再交给 source。库提供通用适配器，供已有单次读取操作的源复用。新 source 可以直接驱动 multishot 事件。第三方增加 pipe 只需满足同一同步数据变换契约，构造函数不按算子名字或“需要队列、时钟、并发”的标签分派。RPC、超时、并发扇出和 channel 都用执行层组合。

下表用语义签名约定第三方组件的接入面。`Sender<T>` 代表成功值为 T 的普通 sender，具体 Zig 类型由编译期推导。

| 接入面 | 语义签名 |
|---|---|
| source 作者 | `feed(consumer) → Sender<R>`。源交付实际的 T，依次等待 `consumer.push(T) → Sender<more 或 end_input>`，正常结束时返回 `consumer.finish() → Sender<R>` 的结果。 |
| pipe 作者 | 可用同步游标表达为 `accept(input)`、`endInput()` 与 `step() → output(value) 或 need_input 或 done`。驱动在 `need_input` 时才补充输入，每次交付一个输出后才再次推进。输入耗尽后允许继续输出尾项，最后返回 `done`。同步解析错误交还驱动。 |
| sink 作者 | `push(output) → Sender<void>`，完成表示结束本次借用或已成功接管所有权。`finish() → Sender<R>` 产生最终值。清理在途操作沿用现有 sender 生命周期。 |

**逐项交付。** 同一条边默认最多一个交付在途。consumer 的交付操作可以挂起。成功时可告诉生产者继续，或当前管道已取得足够输入。这是这一次交付的结果。普通 sink 只需实现写入与正常收尾。纯 pipe 不接收 stop token，不启动 sender。处理失败可沿普通 sender 的错误通道传出，外部取消走既有 stopped 通道。外层 receiver 只收到整次执行的一次终止通知。

**暂停位置。** 若一个 chunk 解出三帧，第二帧写入挂起，驱动要保存输入的有效借用和解码游标。恢复后从第三帧继续，不能重放前两帧，也无需先收集全部输出。可用同步游标实现逐项输出，保存挂起状态的是执行驱动。同步 stage 之间不要求建立子任务。连续同步完成的推进应使用迭代或已有 trampoline，栈深不随输入条数增长。

**完成与尾批。** 正常 EOF 先结束 pipe 的输入，再依次消费尾部输出，最后等待 `sink.finish()`，其结果就是外层成功值。`chunk(32)` 的输出最多含 32 项，并带实际长度。取前五项再分批，应产生一个五项尾批。先分批再取一批，第一批之后不得继续向已结束的下游交付。错误和取消要走清理路径，不能以正常 flush 或事务提交冒充成功。

## 跨越异步边界的所有权

- 串行 echo 可以借用消息直至发送操作完成并清理。驱动在这之前保持底层字节有效。一次接收与连续读取共用连接的解码状态，正常提前结束后，后续读取仍能看到已收但尚未消费的后缀。
- 入队成功表示消息的所有权已经交给队列。跨读写循环的消息必须持有独立存储或可转移的 buffer lease。单独复制一个 slice 不会延长其指向内存的寿命。写端取出后持有该消息，发送清理结束才释放。入队失败、取消或队列内仍有未消费消息时，也必须能确定由哪一方恰好释放一次。
- 同一规则适用于同步 `chunk`。如果一个批次需要 32 个独立的池槽，而接收池只有 16 个，持有全部 lease 等待凑满会阻塞自己。实现需为这种组合选择有界拷贝、可容纳整批的独立存储，或在启动前拒绝无法推进的配置。

## 两条循环如何一起结束

| 事件 | 会话操作应有的行为 |
|---|---|
| 客户端正常半关闭 | 读循环结束输入并关闭队列写端。写循环按序排空，再交付最终成功。 |
| 写入报错，读端在等 socket 数据或队列空位 | 父操作请求停止读端。等待者应响应取消，双方清理完毕，外层报告写入错误。 |
| 下游成功取够数据，读端已开始等下一次 socket read | 管理这对循环的执行层适配器主动停止读分支并等待其清理，保留下游的成功结果。单靠关闭队列叫不醒 socket read。上面完整回显到 EOF 的示例使用普通 `whenAll`。支持提前成功的组合需要显式接入这条停止路径。 |
| 外部取消或连接关闭 | 停止接纳新工作，唤醒队列等待者，退休在途 I/O，释放队列里的拥有型消息。完成仍存活的清理后，按普通 sender 规则结束会话。 |

现有 [Channel](../src/sync/root.zig) 使用分配器和运行时容量，销毁前要求队列及等待者已清空。实现应复用其 FIFO、关闭和取消机制，补充端点及拥有型元素的移交与排空。队列的分配成本按所选实现计算。现有 [multishot 接收](../src/backends/io_uring/recv_source.zig) 的 reactor 线程归还、背压上限、取消后等待最终 CQE 和私有缓冲回退都需要迁移。

## 删除与迁移

| 现有入口或职责 | 替代与删除条件 |
|---|---|
| `src/seq`、根模块 `ex.seq`、`Subscription`、`subscribeInto`、`setNext`、`NextSender` | 提供新构造函数和 source/consumer 驱动，将所有调用方迁入后删除旧模块、导出和实现。仓库最终不保留兼容转发层。 |
| 普通 sender 的 `TransformEach`、`transformEach`、`IgnoreAllValues`、`ignoreAllValues`，以及普通 sender 自动作为单项序列订阅 | 单次异步链用已有 `then`、`letValue`。多项纯变换用 pipe。只消费数据用显式 sink。确有单项 source 需求时显式适配。保留 `ex.Sender(Impl)` 类型工厂，新增小写值工厂 `ex.sender(...)`。根模块中同名形参需避开 Zig 的名称遮蔽。 |
| `seq.Pull`、`io/guarded_sequence`、目录 `entries`、定时器 `ticks` | 迁移按需读取驱动，复用普通 sender 的资源 guard、退休与 cleanup。保留目录名借用期限、tick 取消以及处理失败时的资源退休。 |
| `IoUring.RecvSequence`、`net/pooled_source`、连接和数据报 listener 的 `messages` | 将普通接收、provided-single 与 multishot 接到统一 source。借用与拥有型交付分别约定。保留零长报文、framing、截断、EOF 和未消费后缀。删除旧订阅及逐项 ack 适配。 |
| [echo 示例](../examples/async_echo.zig)、类型测试、旧 ack 的编译失败测试、文档 | 迁移真实使用入口与中英文指南。用 source/pipe/sink 类型错误诊断替换已退役协议的诊断测试，保留原用例覆盖的所有权和取消行为。 |

建议依次落地基础驱动与内存 source/sink、目录与 tick、网络串行路径、拥有型队列与可续读 echo。最后一次对外切换一并删除旧协议。每步都保留相应行为测试。新提案取代[原网络计划](network-api-plan.zh-CN.md)中以 sequence 交付连续消息的约定。

## 实现验收

1. 外部模块可自行定义 source、纯 pipe 和 sink 并传给 `ex.sender`。同一 pipe 可同步处理内存样本。构造与连接无 I/O，每次启动有独立状态，成功、失败和取消各自只交付一次终止结果。
2. 用可控事件让写 A 保持挂起，证实读端已经开始读 B，再放行写 A。队列满时验证生产者挂起，释放一个槽位后恢复，逐字节核对顺序与内容。客户端半关闭后，最后一条回显可读。测试不依赖定时猜测来证明并发。
3. 验证解帧后中途挂起、空输入、尾批和正常提前结束。失败与取消分别在等待 socket、等待槽位、写入和持有借用时触发。检查没有丢失后缀、重复归还、遗漏清理或永久等待。大量同步输入的栈深应有界，普通串行管道不为每项创建队列或堆分配。
4. 在满足平台条件的环境运行 `zig build test-all`、`zig build test-errors`、`zig build test-echo`、`zig build test-echo-multishot` 与 `zig build test-tls`。验证目录、ticks、普通和 pooled 网络路径都走新实现。基准应分别报告串行借用 echo 与显式排队 echo 的吞吐、分配和缓冲占用。
5. **彻底删除 sequence sender 是合并条件。** 检查 `src`、示例、测试、构建清单、基准入口及现行 API 文档，清除旧命名空间、订阅入口、逐项 ack 协议和残留调用。历史设计记录可说明被替代的接口。在同一份检查中确认 multishot、提前结束和慢消费者场景仍有可执行测试。
