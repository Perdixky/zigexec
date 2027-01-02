# 网络

[English](networking.md) · **简体中文** · [文档首页](README.zh-CN.md)

在允许 io_uring 的 Linux 主机上启动[字节流回显服务](../examples/async_echo.zig)。在另一终端执行 `nc 127.0.0.1 9000`，输入一行文字即可看到回显。

```sh
zig build run-async-echo -Dtls=false -- 9000
```

下方的代码示范改用带长度前缀的消息。对应客户端需要在每段负载前发送四字节大端长度。

## 配置并启动服务

`preconnection` 按值保存端点、传输、安全策略和分帧配置，构造时没有 I/O。用 `Endpoint.host`、`ip4`、`ip6`、`unixPath` 或 `unixAbstract` 描述端点。`Address` 表示解析结果或内核返回的具体地址。需要在连接前查看候选地址时，调用 `pc.resolve(ctx, .{ .worker = &worker })`，对返回的候选列表用完后调用 `deinit()`。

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

const cleanup = ex.execution.cleanup;
const Reply = struct {
    stream: Stream,
    lease: net.BufferLease = undefined,
    const Work = cleanup.OnDeinit(net.BufferLease.release).LetValue(ex.VariantSender(Step), .{});

    pub fn call(self: *@This(), item: Stream.OwnedReceive) Work {
        self.lease = item.lease;
        const step: Step = if (item.event.frame()) |frame|
            .{ .send = self.stream.send(frame.payload, .{}).then(more, .{}) }
        else
            .{ .eof = ex.just(true) };
        return cleanup.onDeinit(&self.lease, net.BufferLease.release)
            .letValue(ex.variantSender(step), .{});
    }
};

const Echo = struct {
    const Handle = ex.protocol.sender.ValueOf(Listener.Accept);
    const Loop = Stream.Receive.LetValue(Reply, .{}).RepeatUntil;
    const Work = Loop.LetValue(Stream.ShutdownWrite, .{});
    handle: Handle = undefined,

    pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
        self.handle = handle;
        const stream = self.handle.view();
        const work = stream.receive(.{})
            .letValue(Reply, .{ .stream = stream })
            .repeatUntil()
            .letValue(stream.shutdownWrite(), .{});
        return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
    }
};

fn logError(err: anyerror) void {
    std.debug.print("session error: {s}\n", .{@errorName(err)});
}

fn spawnOne(sessions: ex.AsyncScopeToken, pending: Listener.Pending) !void {
    var session = pending.open().letValue(Echo, .{}).uponError(logError, .{});
    errdefer ex.execution.cleanup.discardSender(&session);
    try sessions.spawn(session);
}

fn acceptLoop(sessions: ex.AsyncScopeToken, listener: Listener)
    Listener.AcceptPending.Then(spawnOne, .{ex.AsyncScopeToken}).Repeat
{
    return listener.acceptPending().then(spawnOne, .{sessions}).repeat();
}

const Serve = struct {
    const Handle = ex.protocol.sender.ValueOf(P.Listen(*ex.IoUring));
    const Work = ex.Just(.{Listener}).LetAsyncScope(acceptLoop, .{});
    handle: Handle = undefined,

    pub fn call(self: *@This(), handle: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(Work, .{}) {
        self.handle = handle;
        const work = ex.just(self.handle.view()).letAsyncScope(acceptLoop, .{});
        return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{});
    }
};

fn run(ctx: *ex.IoUring, env: ex.protocol.environment.Env) !void {
    _ = try pc.listen(ctx, .{}).letValue(Serve, .{}).syncWait(env);
}
```

### 管理会话

端口设为 `0` 时，可在 `Serve.call` 中调用 `listener.localEndpoint()` 读取系统分配的地址。监听、拨号和接纳连接的 sender 移交拥有资源的句柄，需要提供环境分配器。外部 owner 可用 `listenInto`、`initiateInto`、`acceptInto` 或 `pending.openInto`。

1. **接纳**　`listener.acceptPending()` 移交待握手的套接字。将 `pending.open()` 交给子任务，在接纳循环外握手。
2. **限流**　在接纳前获得许可，用 `permit.hold().letValue(pending.open().letValue(Echo, .{}), .{})` 确保先关闭连接再归还许可。
3. **退出**　接入结束后，作用域等待已启动的会话。失败或取消时会请求停止，再等清理完成。可执行示例用 `--max-connections 128` 限制活跃会话，`--sessions N` 限制累计接入数量。

## 选择缓冲区策略

| 回显示例参数 | 每个会话如何处理数据 |
|---|---|
| 默认 | 逐条收发，发送结束后释放消息存储。 |
| `--queued` | 读写分开，直接把收到的帧移进队列，默认容量为 64。 |
| `--pooled` | 同样排队，但复用消息存储。 |
| `--queue-capacity N` | 设置排队模式下的消息数量上限。 |
| `--provided-single` 或 `--multishot` | 使用 io_uring 提供的接收缓冲区。 |

回显示例把 `OwnedReceive` 直接移交给队列，不再为入队复制数据。`--pooled` 将 `pool.allocator()` 传给 I/O 上下文、队列和会话环境，复用已释放的分配。如果应用需要一份独立的副本，可以调用 `Stream.OwnedMessage.init(allocator, frame)`。

```zig
var pool = ex.net.BufferPool.init(allocator, .{ .max_cached_bytes = 4 * 1024 * 1024 });
defer pool.deinit();
var message = try Stream.OwnedMessage.init(pool.allocator(), frame);
defer message.deinit();
```

也可以把 `pool.allocator()` 作为连接分配器传入，复用接收存储。缓冲池必须保持地址稳定，直到所有分配都已释放，包括连接关闭后仍存活的帧。缓冲池按大小分级缓存 64 B 到 64 KiB 的空闲块，更大的请求和对齐要求高于指针对齐的请求直接交给底层分配器。缓存预算不含使用中的内存。跨线程共享池时，底层分配器也需要支持并发。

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

两种接收方式每次都只交付一项。查看 `receive` 结果中的 `item.event` 或 `receiveInto` 的直接结果，用 `.message`、`.fragment`、`.eof` 区分完整消息、片段和正常结束。只关心数据时可用 `item.frame()`，它仅在 EOF 时返回 `null`。空消息和空数据报仍然是有效帧。

- `view.receive(.{})` 移交一个 `Stream.OwnedReceive`。接收缓冲区已耗尽时直接移交底层分配。读端还需保留后续数据或使用内核缓冲池时，只复制当前帧。该分配可在连接关闭后继续使用。保持分配器有效，并对最后的持有者调用 `deinit()`。异步发送时，在 `letValue` 里显式安排发送结束后释放 lease。
- `view.receiveInto(&buffer, .{})` 将数据写入调用方的缓冲区并返回 `Stream.Received`。可直接使用 `syncWait`。长度前缀消息遇到 `MessageBufferTooSmall` 时可换大缓冲区重试。

成功收到一帧就会消费它。下游发送失败或取消不会让这帧再次出现。上面的例子让每次发送成功后返回 `false`，遇到 EOF 时返回 `true`，由 `repeatUntil()` 决定是否继续。

[排队回显示例](../examples/async_echo.zig) 用 `whenAll` 并行运行两个分支。读分支用 `queue.asyncPush(&item)` 移交消息，收到 EOF 后关闭队列。写分支重复 `queue.asyncPop()`，收到 `ChannelClosed` 后正常结束。两个分支共用内联调度器。

`receive` 和 `receiveInto` 共用解码状态和未消费输入。开启 `partial = true` 后，同一长度前缀帧的各片段共享一个 `context.message_id`，最后一片带 `context.end_of_message`。分片发送需要在每一片提供同一 `message_id`，首片提供 `total_bytes`，末片设置 `end_of_message`。流式发送取消时，如果可能已经写出部分数据，连接会终止传输。

UDP 和 Unix 数据报使用 `.transport = .datagram` 与 `framing.datagram`。未连接 listener 收到消息后从 `event.message.context.peer` 取对端地址，回复时显式传入 `.peer`。流用 `view.shutdownWrite()` 半关闭写方向，TLS 同时发送 `close_notify`，读方向可以继续。

自定义流 framer 声明 `Metadata` 和每连接独立的 `Decoder`。`decode` 返回 `framing.Progress(Metadata)`，表示消费的字节和借用的 payload，或继续所需的输入。`eof` 检查未完成状态。定义 `Outgoing` 和 `encodeMessage` 后，`send` 可以接收有类型的完整消息，编码为内联前缀和借用的消息体。
