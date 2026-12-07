# zigexec 异步 I/O 库设计

> A–D 阶段的 Linux 实现及当前接口见 [异步 I/O 使用指南](../async_io.zh-CN.md)。下文保留原始设计和分阶段验收要求。

## 用户入口和范围

把“如何发一次系统请求”留给后端，把“如何读完整、如何安全关闭、如何接受并管理一组连接”放进库。目标调用者只提供地址、缓冲区、选项和处理数据的 sender。本轮已落实阶段 A。第一版以 Linux/POSIX 文件描述符和现有 io_uring 实现为基线，保留 `ex.io.For(*Context)` 以及当前的自由函数。以下 API 中的“拟议”表示设计接口，不能据此假定当前版本已经导出该符号。

| 用户任务 | 公共原语 | 成功结果与语义 |
|---|---|---|
| 流式字节与文件 | `readSome`、`writeSome`、`readExact`、`writeAll` | 单次传输可短读写。exact/all 累积到目标长度，成功返回字节数。一开始即 EOF 和中途 EOF 都使非空的 readExact 报 UnexpectedEof |
| TCP、Unix stream | 已有 `recv`、`send`、`sendAll`、`accept`、`connect`；提供 `recvExact`。拟议 `net.listen`、`net.dial`、`listener.accept`、`stream.shutdownWrite`、`net.serve` | dial 成功交付独占 stream，accept 交付 stream 和 peer endpoint。半关闭只结束发送方向 |
| UDP、Unix datagram | 拟议 `net.bindDatagram`、`socket.recvFrom`、`socket.sendTo` | 每次成功对应一条报文。接收结果包含 copied_len、peer、truncated；零字节报文有效。sendTo 单次发送，短发送作为错误，不能拆包重试 |
| 文件和目录 | 已有 `openAt`、`fsync`、`close`；拟议 `fs.withFile`、`file.readAt`、`file.writeAt`、`dir.statAt`、`renameAt`、`unlinkAt`、`dir.entries` | 位置读写传显式 offset，顺序 I/O 共享文件当前位置。目录枚举产生有界的条目序列 |
| Pipe 和 fd 就绪 | 拟议 `pipe.open`、`readable`、`writable`、`copy` | pipe 两端独立所有权。就绪通知后仍允许 WouldBlock；copy 借用调用方给的 scratch，按读到的实际长度完整写出 |
| 时间与取消 | 已有 `sleepFor`、`withStopToken`、`whenAny`；拟议 `sleepUntil`、`withDeadline`、`withTimeout`、`ticks` | 单调时钟。超时产生 TimedOut，外部取消走 stopped。周期按固定时间轴推进，交付超期次数，避免对慢消费者补发无限积压的 tick |
| 连续接收与消费 | 已有 `IoUring.RecvSequence`；拟议 `stream.chunks`、`listener.connections`、`seq.forEach` | 一次订阅交付多个 item。每项的 next sender 完成并清理后才能归还借用值。订阅只完成一次 |
| 解析域名 | 拟议 `net.resolve`、`net.dialHost` | 数字地址直接解析。域名查找在有界 worker 上执行，结果由指定分配器拥有。连接候选按顺序尝试，沿用同一截止时间 |
| 协调并发 | 已有 `whenAll`、`whenAny`、`CountingScope`；拟议 `sync.Semaphore`、`sync.Channel(T)` | 有界许可与 FIFO 等待，取消时摘除等待节点。底层 socket/file 操作本身无需这些对象 |

## 三层代码如何配合

1. **一次内核请求。** `io.Description`、`io.Sender(Context, kind)`、后端 Request 和 `submit/cancel` 继续服务 read、write、recv 等叶子操作。新增 recvmsg/sendmsg、shutdown、poll、statx 或目录操作时，每个 opcode 负责 SQE 编码、结果解码和最低能力检查。recvmsg 的 peer、长度、iovec、msghdr 和 stat 输出放在最终地址的 operation 中。在 CQE 到达后构造结构化值；不能把地址指向临时 sender，也不能把结构化结果塞进现有的 usize。
2. **可组合的操作。** `io` 层实现 exact/all、copy 和 deadline；net/fs 只绑定句柄、地址与策略。短传输用一个编译期专门化的循环，只存一个子 operation。沿用已有 trampoline 应对同步完成，start、stop callback、cleanup 仍走现有执行协议。普通请求不为队列节点分配堆内存。不可取消的阻塞调用由单独的有界 worker 处理，按最终完成时机返还输入和资源。
3. **资源和服务。** 拟议的 `TcpStream`、`Listener`、`DatagramSocket`、`File`、`Dir` 提供面向资源的方法。传给业务回调的是借用视图。常用入口 `withFile`、`withConnection` 和 `serve` 把 owner 放在 operation 的固定存储内，统一执行 acquire → use → release。可显式 adopt 或 release 裸 fd 与已有 POSIX 代码互操作。Zig 的值可复制，独占 owner 只在稳定地址初始化，通过指针操作；复制一个 fd 整数不产生第二个 owner。

叶操作可以由现有的同步测试 backend 实现。multishot 属于额外能力。拟议的 `stream.chunks` 在缺少 multishot 时重复提交普通 recv，并维持相同的 item 借用期限、FIFO、EOF 与停止语义。后端对单项能力单独探测并缓存，只对“功能不支持”选择备用路径。资源耗尽、权限和调用参数错误须保留本义。

## 公共类型与签名草案

下表用 `S(T)` 代表成功值为 T 的普通 sender，`Seq(T)` 代表成功 item 为 T 的序列。表内名称是 B–D 阶段的拟议 API。实例视图携带具体 context，调用其方法时无需再次传 context。allocator 取自环境或资源构造选项，目录、socket 地址及 timer 参数在 connect 时存到最终 operation 中。路径字符串和数据 slice 按接口文档借用到最终完成。

| 签名 | 结果与所有权 |
|---|---|
| `net.listen(ctx, Endpoint, ListenOptions) → S(Listener)` | 拥有监听 fd；端口 0 可通过 localEndpoint 查询分配的端口。Endpoint 为 IPv4、IPv6（含 scope ID）、Unix 地址的 tagged union；端口对调用者用主机字节序 |
| `net.dial(ctx, Endpoint, DialOptions) → S(TcpStream)` | start 时创建 CLOEXEC socket。创建成功后的 connect 失败、取消、业务交付前出错均由 operation 关闭。Unix stream 使用相同的字节流操作，由 Unix 命名空间提供相应构造器 |
| `listener.accept() → S(Accepted)`，`listener.connections() → Seq(AcceptedView)` | 单次 accept 转移 owner；序列项在确认期间借用，要交给并发会话时由 serve 显式转移给 scope 子节点 |
| `fs.withFile(ctx, dir, path, OpenOptions, use) → S(use.Values)` | 借用 dir，持有打开的 file 直到 use 完成并清理。use 返回的值须可脱离 FileView；借用文件的读写操作都要在 use 内退休 |
| `net.bindDatagram(ctx, Endpoint, Options) → S(DatagramSocket)`，`socket.recvFrom(buf) → S(DatagramInfo)` | DatagramInfo 按值持有源地址。有效数据在 buf 的前 copied_len 字节；用报文标志判断截断，缓冲长度恰等于报文长度也可能是完整报文 |
| `io.copy(reader, writer, scratch, Options) → S(u64)` | 一个在途读或写，读端 EOF 即成功。scratch 长度必须大于零；写完本块才读下块。支持可选最大字节数，达到上限不消费下一字节 |
| `time.withDeadline(ctx, sender, Instant) → S(sender.Values)` | Instant 绑定单调时钟。相对 timeout 在 start 时转换，已到期在新申请 fd 前完成。若多个候选和定时器竞速，只有获胜者可以向业务层交付资源 |
| `seq.forEach(sequence, handler) → S(void)`，`net.serve(ctx, Endpoint, ServeOptions, handler) → S(void)` | 串行 forEach 为每项借用建立确认边界。serve 独立管理多个连接会话；默认 peer reset 只退休该会话，监听失败终止服务，策略可选择首个业务错误终止全组 |

拥有资源的完成值需要额外的执行层设计。现有 receiver 读取的是 `*const Values`，whenAny 可以忽略败者的成功值，不能把可重复复制的裸 fd 包一层就当成可以自由竞速的 owner。B 阶段先发布 scoped 入口：取得 fd 后由操作节点持有，业务获得 view；若节点失去竞速或分发失败，其清理路径关闭 fd。直接返回 owner 的 listen/dial/accept 入口需要显式的一次性交接（例如在稳定的结果槽中 take 到调用方 owner）、未被 take 的回收机制，以及对丢弃结果的算法测试。完成这些前，网络服务可先由 serve/withConnection 内部持有全部句柄。

## 用例和调用形态

以下是拟议的高层调用形态。serve 持有 listener 并管理连接，业务处理函数返回该连接整个会话的 sender。

```zig
const app = net.serve(ctx, endpoint, .{ .max_connections = 128 }, EchoConnection{});
_ = try app.syncWait(.{ .allocator = allocator });

const EchoConnection = struct {
    pub fn call(_: @This(), stream: TcpStreamView) EchoSession {
        return seq.forEach(stream.chunks(.{}), EchoItem{ .stream = stream });
    }
};
```

这里的 EchoItem 用传入的 slice 调用 stream.sendAll。forEach 负责把业务 sender 的成功转换为空确认，保存错误并结束订阅，在资源退休后向外发布错误。若业务需要保留数据到确认之后，须在确认前复制到自己拥有的存储。TCP chunk 不划分应用消息，长度前缀协议应使用 recvExact 读头、校验长度上限、再读 body。

文件转换的对应写法为 `fs.withFile(ctx, dir, path, options, Transform{})`。Transform 得到借用 FileView，显式位置读写能并行，顺序游标由一个 reader 或 writer 串行拥有。中途写入错误可能已修改文件前缀；原子替换由更高层显式组合临时文件、fsync、rename 和目录 fsync。

## 取消、资源退休和错误

| 情形 | 库的责任 |
|---|---|
| start 前已经停止 | 组合操作直接发 stopped，分配或打开之前检查。对于与启动竞争的停止，已经取得的 fd 仍须回收 |
| 读写部分完成 | 已完成字节可能留在缓冲区、文件或套接字中。exact/all 的成功返回完整数量，失败/停止不隐含回滚。需要部分进度的调用者可使用 some 版本 |
| timeout 与成功同时发生 | 只发布一个获胜结果。等待目标和计时器均退休，包括取消 CQE。对返回 owner 的操作，败者若仍成功取得资源必须先 release；只丢弃 whenAny 的获胜标签会漏 fd |
| use 中途失败或停止 | release 在屏蔽业务停止请求的清理环境中执行一次。use 成功而 close 失败时返回 close 错误；use 已失败时保留原始错误，可通过诊断钩子记录清理错误 |
| close 与已有 I/O 并行 | 高层 owner 开始关闭后拒绝新请求，取消并等待已借出的请求和 item，再关闭一次。close 的不确定结果不能触发对同一个整数 fd 的盲目重试 |
| 订阅提前结束 | 停发新 item；还回已经选中的缓冲区，等最后一个内核完成和当前 next sender 清理。当前 RecvSequence 使用 unstoppable 环境并要求 reactor 亲和；公开支持任意 scheduler 前，须补齐跨线程取消和确认回送 |
| 服务停止 | 关闭 admission 并取消 accept，收回尚未分发的已接受 fd，对各会话请求停止，等待 scope.join，最后释放 listener 和 pool。共享 context 继续供其他服务使用 |

withDeadline 对普通值用 whenAny 的“先选胜者、再排空”语义。开放给任意 sender 前须处理资源型结果，以及父 token 和 timeout 同时触发时的单次仲裁。DNS 的阻塞系统调用可能延迟排空，API 必须区分 deadline 被观察到的时间与最终可以释放调用方存储的时间。

## 背压、内存和线程

- serve 在获取可用连接许可后提交 accept，把上限前的积压交给 listen backlog。分配会话或启动 handler 失败，先关闭新 fd，再返还许可。accept 的临时网络错误与全局监听失败分别处理。默认一个连接内允许同时有一个读方向和一个写方向，同方向的多调用必须串行或由调用者显式分配独立请求。
- 收包 ring 的 buffer 个数与内核完成队列容量分别配置。慢消费者导致 buffer 被占用；CQ 满会使有数据的 multishot 提前终止。当前实现对 ENOBUFS 可使用连接私有的 16 KiB 缓冲，serve 的 max_connections 应参与最坏内存预算。拟议 buffer 策略支持有界等待或显式私有缓冲预算，并定义一个连接允许积压的 item 数。
- 目标内存由 pool 数据、环元数据、最大会话数乘每会话存储，以及有界 worker 队列组成。只在有 allocator 的资源/服务入口分配，热路径不隐式复制有效负载。普通文件和网络 continuation 默认运行在 reactor；CPU 密集业务可迁移，库须在退休前将缓冲归还动作送回拥有该环的线程。
- Semaphore 释放时只交给一个等待者，竞争 stop 通过同一锁或原子状态决定获胜方；摘链后再调 receiver。Channel 关闭后拒绝新发送，已有值可 drain，接收端明确区分流结束和零值。初版采用一个带锁的有界队列，测试通过后再决定是否需要无锁实现。

## 分期与交付验收

| 阶段 | 可独立发布的内容 | 回归入口与验收 |
|---|---|---|
| A 字节流 | 网络 recvExact、文件 readExact/writeAll，与 sendAll 共用短传输逻辑；沿用 raw fd 和 For(Context) | 同步 mock 注入短传输、EOF、WriteZero、offset 溢出和取消；真实文件及 socketpair 校验完整输出 |
| B 网络与资源 | 数字 IP/Unix endpoint、listen/dial/accept、withFile/withConnection；UDP recvFrom/sendTo | IPv4/IPv6/Unix 回环，UDP 空报文与截断；失败和取消并发时统计 fd 基线；close 与完成交错 |
| C 服务和时间 | forEach、serve、chunks 的单次/多次 recv 路径、deadline、sleepUntil、周期 timer | 独立停止共享同一 reactor 的一个服务；压力下超时不提前释放缓冲；慢客户端、CQ 满、缓冲耗尽，检查所有 fd 和 buffer 归还 |
| D 扩展 I/O | DNS worker、目录枚举、元数据、原子重命名、pipe/copy、就绪通知、有界 channel 与 semaphore | DNS 延迟取消和队列满，目录项跨批，pipe EOF，channel 关闭与取消，公平性及内存上限 |

性能验收沿用仓库 echo_load 客户端；相同编译器、ring 容量、负载与 CPU 亲和性对照原有 example，在 64 B 和 256 KiB、1/32/256 连接下同时记录吞吐、p99、每次回显的 SQE 和用户态开销。要验证 multishot 的效果，还应记录无 F_MORE 的成功接收比例、CQ overflow 和 ENOBUFS。
