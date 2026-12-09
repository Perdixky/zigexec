# 网络

[English](networking.md) · **简体中文** · [文档首页](README.zh-CN.md)

## 配置并启动服务

`preconnection` 按值保存端点、传输、安全策略和分帧配置，构造时没有 I/O。用 `Endpoint.host`、`ip4`、`ip6`、`unixPath` 或 `unixAbstract` 描述端点。`Address` 表示解析结果或内核返回的具体地址。需要在连接前查看候选地址时，调用 `pc.resolve(ctx, .{ .worker = &worker })`，在 continuation 中取走候选列表，用完后调用 `deinit()`。

```zig
const ex = @import("zigexec");
const net = ex.net;
const format = net.framing.lengthPrefixed(.{ .prefix = .u32_be, .max_message_bytes = 64 * 1024 });
const pc = net.preconnection(.{
    .local = net.Endpoint.ip4(.{ 127, 0, 0, 1 }, 9000),
    .security = .plaintext,
}, format);
const P = @TypeOf(pc);
const Stream = P.Connection.View;

const Reply = struct {
    stream: Stream,
    pub fn call(self: @This(), frame: Stream.Message) Stream.Send {
        return self.stream.send(frame.payload, .{});
    }
};
const Echo = struct {
    const Writes = Stream.Messages.TransformEach(ex.Upstream.LetValue(Reply));
    pub fn call(_: @This(), stream: Stream) Writes.IgnoreAllValues {
        return stream.messages(.{}).transformEach(ex.upstream().letValue(Reply, .{stream})).ignoreAllValues();
    }
};

fn run(ctx: *ex.IoUring, env: ex.Env) !void {
    var listener: P.Listener = .{};
    _ = (try pc.listen(ctx, &listener, .{}).syncWait(env)) orelse return;
    defer _ = listener.close().syncWait(env) catch {};
    _ = try net.serve(listener.view(), .{ .max_connections = 256 }, Echo{}).syncWait(env);
}
```

监听端口可以设为 `0`，成功后用 `listener.localEndpoint()` 查询实际地址。`serve` 持有已接纳的会话，结束时等待它们退出，handler 接收借用的连接视图。自行管理会话时，可以调用 `listener.view().accept(&connection)`。

运行 `zig build run-async-echo -- 9000` 可启动[字节回显示例](../examples/async_echo.zig)。`--provided-single` 和 `--multishot` 让同一个服务使用内核提供的缓冲区。

## 建连和安全配置

配置 `.remote`，再调用 `pc.initiate(ctx, &connection, options)`。可选的 `.local` 用于绑定客户端地址。主机名由系统解析器在指定的 worker 上解析。禁用 TLS 的构建也会链接 libc，以支持主机名解析。对于 IPv6 字面地址，`Address.parse("fe80::1%lo", port)` 支持查询本机接口名。绝对 `options.deadline` 覆盖解析、所有候选和 TLS 握手。若输出 owner 正在建连、正在关闭或已经打开，操作返回 `ResourceBusy`。建连失败后 owner 回到空闲状态。

默认 `.verified` 用 OpenSSL 系统信任库验证原始主机名或 IP。`.tls_client = &config` 指定 `net.TlsClient`，可提供自定义 CA 文件和 ALPN。`.tls_server = &config` 指定 `net.TlsServer`，包含证书链、私钥和可选 ALPN。配置了 ALPN 就要求协商成功。配置指针和其中的字符串要覆盖捕获它的 sender 和使用它的 listener 的生命周期。明文 TCP、UDP 和 Unix socket 显式使用 `.security = .plaintext`。`-Dtls=false` 禁用 OpenSSL，安全请求会返回 `TlsUnavailable`。

owner 必须保持地址稳定，直到 `close()` 完成。关闭会取消并排空活动借用，然后释放 fd 和连接存储。再次使用 owner 前应丢弃旧视图。I/O context 和 worker 要活到操作结束，DNS 取消后 worker 仍可能在运行，并负责释放迟到的结果。

## 收发消息

| 格式 | 行为 |
|---|---|
| `framing.lengthPrefixed` | 大端长度字段加 payload，支持零长消息。超过 `max_message_bytes` 会终止流，帧中途遇到 EOF 返回 `IncompleteMessage`。 |
| `framing.byteStream` | 按有界字节片段交付。`view.reader()` 和 `view.writer()` 可以接入 `ex.io.copy`。 |
| `framing.datagram` | 每次交付一个原生数据报，包括空报文。被截断的报文携带 `context.truncated`，同时从接收队列消费。 |

`view.send(payload, message_context)` 在整条消息提交给本地传输栈后成功。`view.receive(&slot, .{})` 把数据复制到 `slot.storage`，结果区分 `.message`、`.fragment` 和 `.eof`。长度前缀帧遇到 `MessageBufferTooSmall` 时可换大槽重试。`view.messages(.{})` 借出消息，等处理 sender 完成并清理后归还。当一个方向已有操作时，同方向操作返回 `ResourceBusy`，读写可以同时推进。

`receive` 和 `messages` 共用解码状态和未消费输入。开启 `partial = true` 后，同一长度前缀帧的各片段共享一个 `context.message_id`，最后一片带 `context.end_of_message`。分片发送需要在每一片提供同一 `message_id`，首片提供 `total_bytes`，末片设置 `end_of_message`。流式发送取消时，如果可能已经写出部分数据，连接会终止传输。

UDP 和 Unix 数据报使用 `.transport = .datagram` 与 `framing.datagram`。未连接 listener 收到消息后从 `slot.message.context.peer` 取对端地址，回复时显式传入 `.peer`。流用 `view.shutdownWrite()` 半关闭写方向，TLS 同时发送 `close_notify`，读方向可以继续。

自定义流 framer 声明 `Metadata` 和每连接独立的 `Decoder`。`decode` 返回 `framing.Progress(Metadata)`，表示消费的字节和借用的 payload，或继续所需的输入。`eof` 检查未完成状态。定义 `Outgoing` 和 `encodeMessage` 后，`send` 可以接收有类型的完整消息，编码为内联前缀和借用的消息体。
