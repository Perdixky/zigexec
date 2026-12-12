# 网络

[English](networking.md) · **简体中文** · [文档首页](README.zh-CN.md)

在允许 io_uring 的 Linux 主机上启动[字节流回显服务](../examples/async_echo.zig)。在另一终端执行 `nc 127.0.0.1 9000`，输入一行文字即可看到回显。

```sh
zig build run-async-echo -Dtls=false -- 9000
```

下方的代码示范改用带长度前缀的消息。对应客户端需要在每段负载前发送四字节大端长度。

## 配置并启动服务

`preconnection` 按值保存端点、传输、安全策略和分帧配置，构造时没有 I/O。用 `Endpoint.host`、`ip4`、`ip6`、`unixPath` 或 `unixAbstract` 描述端点。`Address` 表示解析结果或内核返回的具体地址。需要在连接前查看候选地址时，调用 `pc.resolve(ctx, .{ .worker = &worker })`，在 continuation 中取走候选列表，用完后调用 `deinit()`。

```zig
const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;
const format = net.framing.lengthPrefixed(.{ .prefix = .u32_be, .max_message_bytes = 64 * 1024 });
const pc = net.preconnection(.{
    .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 9000),
    .security = .plaintext,
}, format);
const P = @TypeOf(pc);
const Listener = P.ListenerView(*ex.IoUring);
const Stream = P.ConnectionView(*ex.IoUring);

fn payload(frame: Stream.Message) []const u8 {
    return frame.payload;
}
fn echo(stream: Stream) ex.Pipeline(Stream.Messages, ex.pipe.Map(payload, .{}), Stream.MessageSink)
    .LetValue(Stream.ShutdownWrite, .{})
{
    return ex.pipeline(stream.messages(.{}), ex.pipe.map(payload, .{}), stream.messageSink())
        .letValue(stream.shutdownWrite(), .{});
}
fn printError(err: anyerror) void {
    std.debug.print("session error: {s}\n", .{@errorName(err)});
}

fn spawnOne(sessions: *ex.CountingScope, env: ex.Env, ticket: Listener.PendingTicket) !void {
    var pending = try ticket.take();
    errdefer pending.deinit();

    const session = pending.open()
        .letValue(echo, .{})
        .uponError(printError, .{});

    try ex.spawn(session, sessions.getToken(), env);
}

fn closeAndJoin(sessions: *ex.CountingScope) ex.CountingScope.Join {
    sessions.close();
    return sessions.join();
}
fn swallowJoinStopped() void {}
fn cancelAndJoinError(sessions: *ex.CountingScope, err: anyerror) ex.CountingScope.Join
    .UponStopped(swallowJoinStopped, .{})
    .LetValue(ex.JustError(.{}), .{})
{
    sessions.close();
    sessions.requestStop();
    return sessions.join().uponStopped(swallowJoinStopped, .{}).letValue(ex.justError(ex.Values(.{}), err), .{});
}
fn cancelAndJoinStopped(sessions: *ex.CountingScope) ex.CountingScope.Join
    .LetValue(ex.JustStopped(.{}), .{})
{
    sessions.close();
    sessions.requestStop();
    return sessions.join().letValue(ex.justStopped(ex.Values(.{})), .{});
}

fn run(ctx: *ex.IoUring, env: ex.Env) !void {
    var sessions: ex.CountingScope = .{};
    defer sessions.deinit();

    const accepting = ex.upstream()
        .letValue(Listener.acceptPending, .{})
        .then(spawnOne, .{ &sessions, env })
        .repeat()
        .letValue(closeAndJoin, .{&sessions})
        .letError(cancelAndJoinError, .{&sessions})
        .letStopped(cancelAndJoinStopped, .{&sessions});

    _ = try pc.listen(ctx, .{})
        .letValue(accepting, .{})
        .syncWait(env);
}
```

### 管理会话

端口设为 `0` 时，系统会自动分配端口。可以在 `.then(...)` 中用 `listener.localEndpoint()` 读取地址。`pc.listen`、`pc.initiate` 和 `listener.accept` 持有底层资源，向下游借出视图，在清理时异步关闭。需长期持有资源时使用 `listenInto`、`initiateInto`、`acceptInto` 或 `pending.openInto`。

1. **接纳**　用 `listener.acceptPending()` 取得一次性票据。在 `then` 中调用 `ticket.take()`，用 `ex.spawn(pending.open()...)` 把 TLS 握手与会话收发交给子任务。
2. **限流**　如需并发上限，在接纳前用 `permits.acquirePermit()` 取得许可。通过 `permit_ticket.take()` 移交许可，用 `permit.hold().letValue(pending.open(), .{}).letValue(...)` 保证先关闭连接再释放许可。
3. **退出**　调用 `sessions.close()` 停止接纳。失败或取消时再调用 `sessions.requestStop()`。最后用 `sessions.join()` 等待会话全部退出。

## 选择缓冲区策略

| 回显示例参数 | 每个会话如何处理数据 |
|---|---|
| 默认 | 借用一条消息，发完再读下一条。 |
| `--queued` | 读写分开，每条消息单独分配，默认队列容量为 64。 |
| `--pooled` | 同样排队，但复用消息存储。 |
| `--queue-capacity N` | 设置排队模式下的消息数量上限。 |
| `--provided-single` 或 `--multishot` | 使用 io_uring 提供的接收缓冲区。 |

`view.messagesOwned(.{})` 为每条消息分配独立存储。`view.messagesOwnedWithPool(.{}, &pool)` 通过 `ex.net.BufferPool` 复用存储，仍会复制负载。缓冲池和分配器应保持有效，直到所有队列排空且所有借出的缓冲区都已归还。缓存按 64 B 至 64 KiB 的二次幂分档，超大消息直接向分配器申请。`max_per_class` 限制每档空闲块数量，`max_cached_bytes` 限制所有空闲块的容量之和。使用中的内存和分配器额外开销另计。

连接的 `preferReceivePool` 是对 io_uring 接收缓冲池的可选提示，TLS 会回退到普通读取。这个内核接收池与上面的消息存储池相互独立。`setReceivePool` 是兼容别名。调用 `Connection.adopt` 时若帧配置无效，描述符仍由调用者持有。

## 建连和安全配置

配置 `.remote`，再调用 `pc.initiate(ctx, options)`（或外部槽位版 `pc.initiateInto(ctx, &connection, options)`）。可选的 `.local` 用于绑定客户端地址。主机名由系统解析器在指定的 worker 上解析。禁用 TLS 的构建也会链接 libc，以支持主机名解析。对于 IPv6 字面地址，`Address.parse("fe80::1%lo", port)` 支持查询本机接口名。绝对 `options.deadline` 覆盖解析、所有候选和 TLS 握手。连接与域名解析需要从环境获取分配器，未提供时返回 `MissingAllocator`。使用 `*Into` 写入外部 owner 时，若槽位非空闲返回 `ResourceBusy`，失败后恢复空闲。

默认 `.verified` 用 OpenSSL 系统信任库验证原始主机名或 IP。`.tls_client = &config` 指定 `net.TlsClient`，可提供自定义 CA 文件和 ALPN。`.tls_server = &config` 指定 `net.TlsServer`，包含证书链、私钥和可选 ALPN。配置了 ALPN 就要求协商成功。配置指针和其中的字符串要覆盖捕获它的 sender 和使用它的 listener 的生命周期。明文 TCP、UDP 和 Unix socket 显式使用 `.security = .plaintext`。`-Dtls=false` 禁用 OpenSSL，安全请求会返回 `TlsUnavailable`。

owner 必须保持地址稳定，直到 `close()` 完成。关闭会取消并排空活动借用，然后释放 fd 和连接存储。再次使用 owner 前应丢弃旧视图。I/O context 和 worker 要活到操作结束，DNS 取消后 worker 仍可能在运行，并负责释放迟到的结果。

## 收发消息

| 格式 | 行为 |
|---|---|
| `framing.lengthPrefixed` | 大端长度字段加 payload，支持零长消息。超过 `max_message_bytes` 会终止流，帧中途遇到 EOF 返回 `IncompleteMessage`。 |
| `framing.byteStream` | 按有界字节片段交付。`view.reader()` 和 `view.writer()` 可以接入 `ex.io.copy`。 |
| `framing.datagram` | 每次交付一个原生数据报，包括空报文。被截断的报文携带 `context.truncated`，同时从接收队列消费。 |

`view.send(payload, message_context)` 在整条消息提交给本地传输栈后成功。`view.receive(&buffer, .{})` 把数据复制到调用方提供的 `buffer`，并在值通道返回 `Received` 联合体（`.message`、`.fragment` 或 `.eof`）。长度前缀帧遇到 `MessageBufferTooSmall` 时可换大缓冲重试。`view.messages(.{})` 借出消息，等处理 sender 完成并清理后归还。当一个方向已有操作时，同方向操作返回 `ResourceBusy`，读写可以同时推进。

`messages(.{})` 返回 source，`messageSink()` 接收流的待编码 payload。数据报 sink 接收带 peer 的完整 `Message`，可直接用 `ex.pipe.identity()` 接到 listener 的 `messages(.{})`。串行管道会等发送操作清理后再交付下一条。用 `ex.pipe.take(n)` 提前成功结束时，已收到的后缀仍可由同一连接续读。

如需独立推进读写，用 `messagesOwned(.{})` 和会话内的 `ex.sync.channel(Stream.OwnedMessage, .{ .capacity = 64 })`（通过 `.letValue` 消费 `ChannelView`），让读分支写入 `q.writer()`，写分支从 `q.reader()` 读取并映射 `item.frame.payload`。入队成功才会移交拥有权。用 `ex.whenAll(.{ read, write })` 等待读端在 EOF 关闭队列和写端排空。下游可提前成功时，用 `read.finishWith(write)`（或 `ex.finishWith(read, write)`）取消仍在等待的读端。队列在所属 operation 清理时自动排空并释放。拥有型消息复制 payload，metadata 须为独立存储的值。参见[流水线契约](pipelines.zh-CN.md)。

`receive` 和 `messages` 共用解码状态和未消费输入。开启 `partial = true` 后，同一长度前缀帧的各片段共享一个 `context.message_id`，最后一片带 `context.end_of_message`。分片发送需要在每一片提供同一 `message_id`，首片提供 `total_bytes`，末片设置 `end_of_message`。流式发送取消时，如果可能已经写出部分数据，连接会终止传输。

UDP 和 Unix 数据报使用 `.transport = .datagram` 与 `framing.datagram`。未连接 listener 收到消息后从 `event.message.context.peer` 取对端地址，回复时显式传入 `.peer`。流用 `view.shutdownWrite()` 半关闭写方向，TLS 同时发送 `close_notify`，读方向可以继续。

自定义流 framer 声明 `Metadata` 和每连接独立的 `Decoder`。`decode` 返回 `framing.Progress(Metadata)`，表示消费的字节和借用的 payload，或继续所需的输入。`eof` 检查未完成状态。定义 `Outgoing` 和 `encodeMessage` 后，`send` 可以接收有类型的完整消息，编码为内联前缀和借用的消息体。
