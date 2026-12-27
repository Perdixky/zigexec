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

fn more() bool {
    return false;
}

const Step = union(enum) {
    eof: ex.Just(.{bool}),
    send: Stream.Send.Then(more, .{}),
};

fn reply(stream: Stream, item: Stream.Borrowed) ex.VariantSender(Step) {
    const frame = item.frame() orelse return ex.variantSender(Step{ .eof = ex.just(true) });
    return ex.variantSender(Step{ .send = stream.send(frame.payload, .{}).then(more, .{}) });
}

const Echo = Stream.Receive.LetValue(reply, .{Stream}).RepeatUntil;
fn echo(stream: Stream) Echo.LetValue(Stream.ShutdownWrite, .{}) {
    return stream.receive(.{})
        .letValue(reply, .{stream})
        .repeatUntil()
        .letValue(stream.shutdownWrite(), .{});
}

fn logError(err: anyerror) void {
    std.debug.print("session error: {s}\n", .{@errorName(err)});
}

fn spawnOne(sessions: ex.AsyncScopeToken, ticket: Listener.PendingTicket) !void {
    var pending = try ticket.take();
    errdefer pending.deinit();
    try sessions.spawn(pending.open().letValue(echo, .{}).uponError(logError, .{}));
}

fn acceptLoop(sessions: ex.AsyncScopeToken, listener: Listener)
    Listener.AcceptPending.Then(spawnOne, .{ex.AsyncScopeToken}).Repeat
{
    return listener.acceptPending().then(spawnOne, .{sessions}).repeat();
}

fn run(ctx: *ex.IoUring, env: ex.Env) !void {
    _ = try pc.listen(ctx, .{}).letAsyncScope(acceptLoop, .{}).syncWait(env);
}
```

### 管理会话

端口设为 `0` 时，系统会自动分配端口。可以在 `.then(...)` 中用 `listener.localEndpoint()` 读取地址。`pc.listen`、`pc.initiate` 和 `listener.accept` 持有底层资源，向下游借出视图，在清理时异步关闭。需长期持有资源时使用 `listenInto`、`initiateInto`、`acceptInto` 或 `pending.openInto`。

1. **接纳**　用 `listener.acceptPending()` 取得一次性票据。在 `then` 中调用 `ticket.take()`，用 `sessions.spawn(pending.open()...)` 把 TLS 握手与会话收发交给子任务。
2. **限流**　如需并发上限，在接纳前用 `permits.acquirePermit()` 取得许可。通过 `permit_ticket.take()` 移交许可，用 `permit.hold().letValue(pending.open(), .{}).letValue(...)` 保证先关闭连接再释放许可。
3. **退出**　接入结束后，作用域等待已启动的会话。失败或取消时会请求停止，再等清理完成。可执行示例用 `--max-connections 128` 限制活跃会话，`--sessions N` 限制累计接入数量。

## 选择缓冲区策略

| 回显示例参数 | 每个会话如何处理数据 |
|---|---|
| 默认 | 借用一条消息，发完再读下一条。 |
| `--queued` | 读写分开，每条消息单独分配，默认队列容量为 64。 |
| `--pooled` | 同样排队，但复用消息存储。 |
| `--queue-capacity N` | 设置排队模式下的消息数量上限。 |
| `--provided-single` 或 `--multishot` | 使用 io_uring 提供的接收缓冲区。 |

`Stream.OwnedMessage.init(allocator, frame)` 将消息复制到独立存储，`initFromPool(pool, frame)` 复用缓冲区。通过 `hold()` 将租借期延长到异步清理结束。所有租借归还后才能销毁缓冲池。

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

`view.send(payload, message_context)` 在整条消息提交给本地传输栈后成功。每个方向同时只允许一个操作，冲突时返回 `ResourceBusy`。读写可以并行。

两种接收方式每次都只交付一项。用 `.message`、`.fragment`、`.eof` 区分完整消息、片段和正常结束。只关心数据时可用 `item.frame()`，它仅在 EOF 时返回 `null`。空消息和空数据报仍然是有效帧。

- `view.receive(.{})` 返回 `Stream.Borrowed`。连接在建立时保存 `Env.allocator`，按需分配并复用接收缓冲区。通过 `adopt` 接管已有套接字时使用显式传入的分配器。分配器必须存活到连接关闭完成。借用的帧在下游处理与清理期间保持有效，操作重置或清理后失效。请在 `then` 或 `letValue` 中处理，跨轮保存时复制到独立存储。
- `view.receiveInto(&buffer, .{})` 将数据写入调用方的缓冲区并返回 `Stream.Received`。可直接使用 `syncWait`。长度前缀消息遇到 `MessageBufferTooSmall` 时可换大缓冲区重试。

成功收到一帧就会消费它。下游发送失败或取消不会让这帧再次出现。上面的例子让每次发送成功后返回 `false`，遇到 EOF 时返回 `true`，由 `repeatUntil()` 决定是否继续。若要在同一条链中启动另一个独立的读操作，先用 `retire()` 结束前一次借用。

[排队回显示例](../examples/async_echo.zig) 用 `whenAll` 并行运行两个分支。读分支用 `queue.asyncPush(&item)` 移交消息，收到 EOF 后关闭队列。写分支重复 `queue.asyncPop()`，收到 `ChannelClosed` 后正常结束。两个分支共用内联调度器。

`receive` 和 `receiveInto` 共用解码状态和未消费输入。开启 `partial = true` 后，同一长度前缀帧的各片段共享一个 `context.message_id`，最后一片带 `context.end_of_message`。分片发送需要在每一片提供同一 `message_id`，首片提供 `total_bytes`，末片设置 `end_of_message`。流式发送取消时，如果可能已经写出部分数据，连接会终止传输。

UDP 和 Unix 数据报使用 `.transport = .datagram` 与 `framing.datagram`。未连接 listener 收到消息后从 `event.message.context.peer` 取对端地址，回复时显式传入 `.peer`。流用 `view.shutdownWrite()` 半关闭写方向，TLS 同时发送 `close_notify`，读方向可以继续。

自定义流 framer 声明 `Metadata` 和每连接独立的 `Decoder`。`decode` 返回 `framing.Progress(Metadata)`，表示消费的字节和借用的 payload，或继续所需的输入。`eof` 检查未完成状态。定义 `Outgoing` 和 `encodeMessage` 后，`send` 可以接收有类型的完整消息，编码为内联前缀和借用的消息体。
