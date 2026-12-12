# zigexec 网络 API 替换计划

连续消息交付接口已由[数据流水线提案](sender-pipeline-proposal.zh-CN.md)取代。

设计基线为 `8034378`。交付目标是一次破坏兼容的 `ex.net` 替换。用户用预连接描述端点、传输、安全和分帧需求，通过普通 sender 建连和执行单次操作，通过 stdexec sequence 消费连续交付。本文是实施计划，文中的 Zig 签名和错误名是目标接口。

参考 P3482R1 的预连接、默认安全、按能力区分连接角色以及消息化 I/O。该提案仍在 SG4 讨论，分帧器的具体接口和部分接收形式尚未定稿。下述 Zig 类型、所有权、并发限制和资源预算属于本库设计。[P3482R1](https://open-std.org/JTC1/SC22/WG21/docs/papers/2025/p3482r1.html) · [WG21 跟踪](https://github.com/cplusplus/papers/issues/2151) · [RFC 9622](https://www.rfc-editor.org/rfc/rfc9622.html) · [RFC 9623](https://www.rfc-editor.org/rfc/rfc9623.html)

## 1. 发布边界

- 首版支持 IPv4、IPv6、主机名与数字端口、Unix 路径和抽象地址。交付 TCP 流、UDP 数据报、Unix stream/datagram、可靠流上的 TLS 客户端与服务端。保留原有监听端口为零、查询实际端点、半关闭、未连接数据报回复、多会话服务和 io_uring multishot 能力。
- 硬要求必须有真实实现。QUIC、DTLS、对等 rendezvous、多路径、迁移事件和 0-RTT 列为后续能力。首版不导出占位操作。请求当前后端不能满足的安全与传输组合，在建立连接前报告原因。
- 把新实现落在现有 `src/net`。迁移使用一个开发分支和一次对外切换。旧发布版仅通过 Git 提交或已编译的基准二进制对照。合并时只有一套公开网络 API、一条建连路径、一套消息收发状态和一个面向用户的 echo 服务。
- `ex.io` 继续提供 fd 读写、文件、管道等底层原语。网络层调用这些原语。执行器、sender/control flow 和操作地址稳定性均沿用现有协议。网络功能不引入第二套循环、任务或取消协议。

## 2. 用户看到的 API

| 类型或操作 | 契约 |
|---|---|
| `Endpoint`、`Address` | Endpoint 描述主机名和端口、具体 IP 地址或 Unix 名称。Address 保存解析或内核返回的具体地址。IP scope id 和 Unix 抽象地址按长度保存。解析候选保留原始服务身份，供 TLS 验证。 |
| `net.preconnection(options, framer)` | 返回可复用、只读的有类型配置值。包含可选本地和远端端点、传输和安全要求，以及 framer 配置。构造时不打开 fd、不启动 DNS。复制配置不会复制运行中的 parser。 |
| `pc.resolve(ctx, options)` | 普通 sender，返回可取得所有权的候选列表。显式查询和自动建连复用同一解析器。已知地址直达；DNS 使用 worker，不阻塞 reactor。 |
| `pc.initiate(ctx, &connection, options)` | 普通 sender。成功时把连接安装到调用者提供的空 owner，完成值为空。要求远端，可指定本地绑定。fd 和 TLS 状态在成功交接前由 operation 独占。 |
| `pc.listen(ctx, &listener, options)` | 普通 sender。要求本地端点，成功后可查 `listener.localEndpoint()`。流式 listener 提供 `accept(&connection)`。数据报 listener 提供 `receive`、`messages` 和 `send`，收件结果含 peer，回复时显式传 peer。UDP 的 `listen` 实现是绑定端点。 |
| `connection.send(message, context)` | 普通 sender。传入的内容和 context 中的借用有效至操作清理。成功表示整条消息已交给本地传输栈，返回空值。TCP 短写在同一操作内推进；数据报一次提交，短发报错。 |
| `connection.receive(&out, options)` | 单次接收普通 sender。out 是调用者拥有的消息槽，含存储与元数据。结果区分收到了消息或片段、干净 EOF；错误和取消走各自 completion。成功返回后内容由调用者持有，可跨异步边界。 |
| `connection.messages(options)` | 产生借用消息的 sequence。每项覆盖一条消息或显式开启的一个片段。处理链结束并完成清理后确认当前项。干净 EOF 以序列成功结束。可接 `transformEach(...).ignoreAllValues()`。 |
| `net.serve(listener, policy, handler)` | 可选服务 sender。负责有界接纳、会话 owner、取消和 join。handler 接收借用连接并返回其生命周期 sender。每个会话可独立推进。 |
| `connection.shutdownWrite()`、`owner.close()` | 流支持有序半关闭。close 停止接纳新操作，取消并排空活动借用，然后释放资源。数据报类型仅暴露适用操作。 |

`Preconnection` 提供相应的 `Connection` 和 `Listener` 关联类型；构造 sender 的方法有对应的大驼峰返回类型，沿用仓库惯例。按使用方式在编译期区分流与数据报、客户端与 listener 的操作集合。在此集合内运行期选择满足约束的候选地址或协议栈。具体的 fd、buffer group、CQE 和 TLS 引擎对象都不出现在消息 API 中。

以下是目标用法。每个会话的 `HandleFrame` 可以直接返回 `connection.send(frame.payload, .{})`，发送清理完成后再归还该帧的借用。

```zig
const pc = net.preconnection(.{
    .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 9000),
    .transport = .reliable_stream,
    .security = .plaintext,
}, net.framing.lengthPrefixed(.{ .prefix = .u32_be, .max_message_bytes = 64 * 1024 }));

var listener: @TypeOf(pc).Listener = .{};
_ = (try pc.listen(ctx, &listener, .{}).syncWait(env)) orelse return;
defer _ = listener.close().syncWait(env) catch {}; // 示例省略关闭错误上报
_ = try net.serve(listener.view(), .{ .max_connections = 256 }, Echo{}).syncWait(env);
```

`Echo.call` 借用已建立的 `conn`，其函数体为：

```zig
const respond = ex.upstream().letValue(HandleFrame, .{conn});
return conn.messages(.{}).transformEach(respond).ignoreAllValues();
```

## 3. 必须先固定的语义

### 建连、策略与资源

1. 配置按值捕获。主机名、信任配置或证书材料须由配置持有，或显式借用有独立生命周期的 provider；向用户标明每个借用有效期。构造 sender 时固定本次请求的配置，随后更改配置只影响以后构造的 sender；启动时才执行 I/O。解析结果、候选 fd、decoder 和 TLS 会话均为每次启动独立的状态。
2. 选择过程依次处理本地/远端兼容性、角色、可靠性、顺序、消息边界和安全。硬约束 require/prohibit 先过滤，prefer/avoid 仅排序，无偏好采用稳定顺序。首版只公开可兑现的属性。上层 framer 可为可靠流兑现应用消息边界；它不赋予数据报可靠性。后端不可用、约束冲突、地址解析失败和全部连接失败须能区分。
3. 所有候选共享同一个绝对 deadline，覆盖解析、拨号和握手。首版复用已有的逐地址尝试；遇到地址级失败可继续，外部停止和不可恢复的配置、安全失败立即结束。若后续启用候选竞速，以首个**完全通过安全验证**的连接胜出，排空其余操作；普通 `whenAny` 的首个错误语义不能直接用于这里。
4. owner 提供 view() 借用和 close()；示例中的 listener.view() 与服务交付的 conn 均为 view。owner 必须在稳定地址、处于空闲状态；对同一输出槽并发启动返回 `ResourceBusy`。在最终成功交接前发生错误、取消或超时，回收临时资源并使输出槽恢复为空。阻塞 DNS 若不能立即撤销，worker 持有独立状态；deadline 竞争成功后可先完成用户操作，迟到结果必须释放且不得访问已销毁的 operation。close 与最后一个完成回调竞态由底层 guard 管理。资源可在 completion/cleanup 允许的位置销毁；同一 operation 只启动一次。
5. 公网客户端默认验证服务端身份，使用原始 DNS 名或预期 IP 身份；DNS 解析到 IP 后仍保留原始验证目标。服务端安全监听要求可用的证书与私钥。明文 TCP、UDP、Unix IPC 必须显式选用相应安全配置。TLS 不可用、校验失败、只支持 UDP 却要求安全等情况显式报错。构建可关闭 TLS，默认安全契约仍生效。
6. 推荐首个安全 provider 采用 OpenSSL，通过非阻塞 TLS 引擎和已有传输收发驱动握手、读写及关闭，统一管理加密方向的 I/O；同一 fd 只能由一个 reader 驱动。构建阶段验证依赖、客户端/服务端、DNS/IP 验证和 ALPN 所需能力。测试使用本地 CA。区分正常 close_notify、异常截断和超时。[身份验证](https://docs.openssl.org/3.5/man3/SSL_set1_host/) · [异步推进](https://docs.openssl.org/3.5/man3/SSL_get_error/) · [TLS 关闭](https://docs.openssl.org/3.5/man3/SSL_shutdown/)

### 消息与 framer

- `MessageContext` 只包含逐消息的信息，如数据报 peer、部分消息的标识和边界。allocator、stop token 和 scheduler 属于执行环境；pool 容量和 private fallback 上限属于后端配置；最大消息长度属于 framing policy。协议特有元数据由 framer 的关联类型表达。
- 首版内置三种行为。原生 datagram 保留空报文和报文边界；length-prefixed 流可配置大端前缀和长度上限；显式 byte-stream 模式按有界片段交付，供透明转发和原始 echo 使用。最后一种模式的分块没有应用消息边界。流式 `io.copy` 通过同一传输状态的 reader/writer 视图实现；活动的消息 reader 或 TLS 层独占读取权。
- Framer 在每个连接中保存状态。入站接口报告“消费了多少字节、需要更多输入、产出消息/片段或错误”，另有 EOF 收尾；出站接口把一个有类型的消息编码为有界的一个或多个 buffer。一次输入可交付零到多项，未消费尾部在下一次需求时继续。解析必须取得进展或等待输入。长度算术先检查溢出和配置上限；截断前缀或半条 payload 遇 EOF 返回 `IncompleteMessage`。
- 一次接收与连续序列共用一个连接级接收引擎、一份 framer 状态和同一份未消费尾部。连续调用 receive，或从单次接收切换到序列，都能继续读取上一次留下的消息。同方向重叠的 receive/订阅明确返回 `ResourceBusy`；一读一写可并行。首版同方向重叠发送也返回 busy，避免两个前缀帧在短写重试时交错。订阅停止或提前结束时保留已接纳但尚未消费的数据，移交到连接级有界队列；关连接时统一丢弃并退休。若后端处理异常导致无法确定字节位置，连接标记终止。
- `messages` 可以借用当前缓冲中的完整帧。跨 chunk 时，将不完整部分移入**有上限**的连接存储并确认旧 chunk，给下一段腾出空间。同一个 chunk 含多帧时，依次确认，最后一帧清理后归还其底层 buffer。内核可在消费者暂停时继续产生 CQE，需限制待交付内存和私有降级存储。超过预算时执行明确的背压/结束策略，不能丢弃 TCP 字节后继续解析。
- 单次 receive 面向自有存储；完整消息模式遇用户容量不足必须说明结果及对下一条消息的影响。首版约定长度前缀流保留待取消息，可换大槽重试，仍受最大帧长限制；超过协议上限为连接错误。完整帧预期的部分接收按同一消息 ID 连续交付，只有最后一片设置 end_of_message。数据报若被内核截断，返回带 `truncated` 标记的事件并消费该报文，下一次接收从下一报文开始。部分交付须显式启用，暴露消息关联与最终片段；UDP 已丢失的尾部不能当作可继续读取的片段。
- 完整模式下发送一条完整消息；需要分片写入时，send 的 context 携带消息 ID 及 end_of_message，直到收尾前独占该方向。长度前缀发送在首片提供总长度，校验最终累计长度；原生数据报仅接受完整报文；各 framer 明确支持的发送形式。操作取消后若帧的部分字节已经发出，不得把同一连接重新交给下一次普通发送造成协议错位。首版关闭受影响的流并排空；接收取消若能保留准确的解码位置则允许恢复，否则关闭。EOF、空消息、stopped、超时、裸 TCP reset 分别建模并测试。
- 序列只用已有 subscribe/setNext 协议。item 的处理 sender 完成并清理后才可复用其存储；最后一个 CQE、取消完成、离开 reactor 的 ack 和待处理项都退休后，才发外层终止。一次性消费与流式消费共享收发引擎，但对外分别提供清晰的所有权。

## 4. 删除和迁移清单

| 旧表面或实现 | 新归属及删除条件 |
|---|---|
| `dial`、`dialRaw`、`dialHost`、`withConnection` 及对应返回类型、顶层 `resolve` | 合到 `pc.initiate` / `pc.resolve`。迁入 `address_lookup`、候选重试、deadline 和错误分类，删除旧公开路径与重复的建连状态。 |
| 顶层 `listen`、`bindListener`、`BoundListener`、`withListener`、`acceptRaw`、旧的 `Accepted` ticket/view 和 `connections()` | 合到 `pc.listen`、`listener.accept(&out)` 和服务适配器。迁移实际端点查询、权限控制与有界接纳，删除借用连接的隐式串行循环。 |
| `TcpStream[View]`、`DatagramSocket[View]`、`bindDatagram`、`sendTo/recvFrom`、`DatagramInfo`、`net.unix.*` 别名 | 迁为有类型的连接/监听 owner 与消息 API。Unix、无连接数据报、peer、空报文、截断均有迁移用例。 |
| `ChunkOptions.pool`、公开 `chunks()`、连接上的对外 pool 字段 | 下沉到私有传输引擎。单次 recv、provided-single、multishot 是同一个高层 API 的后端执行方式；ring 注册与归还留在所属 reactor。 |
| `serve(ctx, endpoint,…)` 与 `serveOn(listener,…)` | 仅留 `serve(listener, policy, handler)`。复用已有许可、会话作用域、错误策略和 join。 |
| 手写服务示例及基准入口 | 迁移 `examples/async_echo.zig` 为唯一公共服务示例；替换 `tcp_echo.zig`、`provided_echo.zig` 的手工接纳/订阅代码。构建目标和压测驱动指向同一服务实现，旧 CLI 的 once、统计、缓冲数、队列大小、NODELAY 由测试薄入口提供。历史报告用原提交链接保存可复现性。 |

与文件/管道共用的 fd owner、guard、worker 和 I/O 操作继续复用；只删除网络专属的重复封装。受影响的返回类型、导出、文档、CLI 和调用方随对应切换一起迁移。

## 5. 实施顺序与退出条件

| 阶段 | 产出 | 进入下一阶段的条件 |
|---|---|---|
| 0　冻结基线 | 记录旧版测试、示例 CLI 和相同机器上的基准；列出公开符号和所有消费者。保留对照二进制及其提交、构建参数。 | 能复跑旧行为和性能；覆盖新旧操作的映射完整。 |
| 1　连接前模型与所有权 | Endpoint/Address、Preconnection、候选过滤、空 owner 交接；迁入 DNS、TCP/Unix/UDP 建连、监听及取消逻辑。 | mock 验证零 I/O 构造、失败槽恢复和候选选择；真实回环验证三类传输及端口零。 |
| 2　统一收发与分帧 | 一个连接读引擎和写引擎，交付 receive/messages/send、三种 framer、半关闭和有界存储。先接单次后端作为正确性参照。 | 任意拆分/合并、尾部保留、空报文/EOF、短写、取消、中途切换消费形式均通过。 |
| 3　接入 multishot | 同一引擎接 provided ring 和连续 CQE，补齐跨调度器确认、取消排空、单槽及回退。 | 同一组消息输入在三种接收模式下得到相同内容和终止结果；压力结束后所有槽归还。 |
| 4　安全传输 | TLS 握手、验证、ALPN、密文收发及关闭接入同一候选/连接生命周期；在下层传输和应用 framer 之间处理 TLS。 | 验证通过才交出连接。默认客户端可用；证书、身份、信任、停止、超时和截断用例通过；关闭 provider 的构建拒绝安全请求。 |
| 5　单次切换与删除 | 切换 `ex.net` 导出、服务、示例、基准、文档及所有测试；移除临时接线和清单中的旧实现。 | 构建安装的示例与压力测试运行同一条公共路径。源码扫描和编译期检查确认旧入口不可用。 |
| 6　行为及性能验收 | 运行完整矩阵，记录与基线的差值、原因和最终支持范围。 | 全部功能门通过，资源归零；可重复的回归完成归因和修复，或有明确记录的功能成本。 |

阶段 1–4 属于同一替换工作，可在内部类型和小范围测试上迭代。阶段 5 是唯一对外切换点。首版完成要求包含阶段 4；发布裸 TCP 和一个预留的 TLS 枚举不能算完成。

## 6. 测试与性能验收

- **类型和所有权**：自由构造/方法返回类型、sequence 与普通 sender 可组合、owner 忙/空/已关闭、take/close/stop 的竞态、取消后只完成一次。用 failing allocator、fd 计数和池归还计数检查所有错误出口。慢 DNS 阻塞在 worker 时允许物理回收延迟，但对外取消契约、剩余状态所有者和最终回收都要测试。
- **建立连接**：IPv4/IPv6/Unix；名称解析为空、首地址失败次地址成功、超时覆盖 DNS 和握手、硬约束冲突、监听失败、listener 关闭时 accept 正在等待。UDP 无连接接收必须能给两个不同 peer 分别回复。
- **消息**：每个前缀字节边界、随机拆包与粘包、同一块多个完整消息、零长消息、最大合法长度及其后一字节、恶意长度、EOF 在消息任意位置、重复 receive、订阅提前退出后的缓冲处理。验证数据报截断后第二个报文仍正确、短写不会合并帧。
- **并发和内核**：用慢消费者、跨线程 ack、池仅一个槽、ENOBUFS、取消与 terminal CQE 交错、连接 reset、服务满载和 idle peer。所有消息断言以内容和顺序为准，不依赖内核恰好分成几个 CQE。
- **安全**：本地受信 CA 的成功连接、错误主机名/IP、无信任链、证书过期、ALPN 冲突、对端握手中止、握手时超时与取消、TLS close_notify 与底层 EOF、默认安全不能暗降明文。
- **工程验收**：`zig build` 和 `zig build test test-errors test-io test-echo test-echo-multishot`；补充 TLS 验证到构建测试。跑中英文指南和安装后的示例，检查 README、导出和基准脚本；历史结果不重写。真实内核测试与 mock 测试分别报告。
- **性能**：用相同 Zig/ReleaseFast、CPU 亲和性、TCP_NODELAY、ring/pool 大小和负载交错比较基线与新版本。原始字节模式保留 64 B、4 KiB、256 KiB 和并发 1/32/256；单独比较长度前缀与 TLS，保持双方线协议相同。报告吞吐、p99、CPU/echo、用户态与内核态 cycles、每消息分配和拷贝、峰值积压及 ENOBUFS。预热后的借用完整帧快路径应无需逐帧堆分配；跨块拷贝与慢消费者的内存须在预算内。重复运行确认差异超过波动后再判断回归。

前次单槽原型已验证一次输入可交付多个消息、一个消息可跨多个 chunk。这是阶段 2–3 的依据，不能替代正式的新 API、真实 TCP/TLS 验证及基准。

## 仓库落点

公开入口和导出集中于 [net/root.zig](../src/net/root.zig)；从 [resolve.zig](https://github.com/Perdixky/zigexec/blob/bb287f8/src/net/resolve.zig) 迁入解析和候选尝试，从 [serve.zig](https://github.com/Perdixky/zigexec/blob/bb287f8/src/net/serve.zig) 迁入接纳与排空策略。[recv_sequence.zig](https://github.com/Perdixky/zigexec/blob/bb287f8/src/backends/io_uring/recv_sequence.zig) 管理 ring 借用和退休，[resource.zig](../src/io/resource.zig) 提供通用资源管理。基准复用 [run.py](../benchmarks/run.py)，真实网络验证进入 [async_io_uring.zig](../tests/async_io_uring.zig) 和 [tcp_echo.py](../tests/tcp_echo.py)。
