# TCP、UDP 和 Unix 套接字

[English](networking.md) · **简体中文** · [文档目录](README.zh-CN.md)

## 编写连接服务

每个 handler 接收一个流视图，并返回处理该连接的 sender。这个 echo 服务会完整回写收到的 slice，等回写完成并清理后，再确认该项。

流视图用小驼峰命名方法，用大驼峰命名返回类型。返回值声明可直接写 `Stream.SendAll`，用 `stream.sendAll(bytes)` 构造 sender。 `Stream.Chunks` 是 `stream.chunks(options)` 返回的序列类型。

```zig
const std = @import("std");
const ex = @import("zigexec");
const C = *ex.IoUring;
const Stream = ex.net.TcpStreamView(C);

const EchoChunk = struct {
    stream: Stream,
    pub fn call(self: @This(), bytes: []const u8) Stream.SendAll {
        return self.stream.sendAll(bytes);
    }
};

const Echo = struct {
    const Writes = Stream.Chunks.TransformEach(ex.Upstream.LetValue(EchoChunk));

    pub fn call(_: @This(), stream: Stream) Writes.IgnoreAllValues {
        const write = ex.upstream().letValue(EchoChunk, .{stream});
        return stream.chunks(.{}).transformEach(write).ignoreAllValues();
    }
};

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const ctx = try ex.IoUring.init(allocator, .{});
    defer ctx.deinit();
    const endpoint = try ex.net.Endpoint.parse("127.0.0.1", 9000);
    const service: ex.net.Serve(C, Echo) = ex.net.serve(ctx, endpoint, .{ .max_connections = 128 }, Echo{});
    _ = try service.syncWait(.{ .allocator = allocator });
}
```

[仓库示例](../examples/async_echo.zig)还可以指定端口和 multishot 缓冲池。它先用 `withListener` 取得并打印实际监听地址，再启动 `serveOn`。用 `zig build run-async-echo -- 9000` 运行。

`max_connections` 限制服务接纳的活动连接。需要在会话失败时终止服务，可设置 `.session_errors = .fail_fast`。应用可给服务传入 stop token，并由 owner 请求停止。服务会停止接收新连接并等待现有会话收尾。同一个 context 还可以为其他服务继续处理 I/O。

适配器接收每一项的 sender。该项完成并清理后，生产者才可回收借出的切片。`ignoreAllValues` 返回代表整个订阅的普通 sender。序列自身出错或停止时直接转发该信号；序列正常结束时才交付记录的首个 item 错误或停止。 [stdexec transform_each](https://github.com/NVIDIA/stdexec/blob/9c452a021bec0d8ddc66d40088b5d3843e2aa24c/include/exec/sequence/transform_each.hpp) · [stdexec ignore_all_values](https://github.com/NVIDIA/stdexec/blob/9c452a021bec0d8ddc66d40088b5d3843e2aa24c/include/exec/sequence/ignore_all_values.hpp)

## 选择传输方式

| 需求 | 入口 | 结果 |
|---|---|---|
| 读取部分字节 | `stream.recv(buffer)` | 已读字节数，EOF 时为 0 |
| 读取定长帧 | `stream.recvExact(buffer)` | 完整字节数，或 `UnexpectedEof` |
| 发送整个 payload | `stream.sendAll(bytes)` | 完整字节数。出错或停止时可能已发送前缀 |
| 结束发送、继续接收 | `stream.shutdownWrite()` | 空成功元组 |
| 连续处理字节流 | `stream.chunks(options).transformEach(adaptor).ignoreAllValues()` | EOF、出错或停止后，等待当前项确认再完成 |

TCP chunk 的边界由接收操作决定。对于长度前缀协议，先用 `recvExact` 读取报头，校验长度后再读取正文。Chunk slice 在 handler sender 完成且清理之前有效。需要在之后访问数据时，先复制所需的字节。提供缓冲区模式下，handler 可以在其他调度器完成，缓冲区由 reactor 归还。

## 地址、客户端连接和 DNS

- 用 `Endpoint.parse("127.0.0.1", port)` 或 `Endpoint.parse("::1", port)` 构造数字 IP 地址，也可传入带数字 scope ID 的 IPv6 地址。Unix 地址使用 `Endpoint.unixPath` 或 `Endpoint.unixAbstract`。文件系统中的套接字路径由应用管理。
- `net.withConnection(ctx, endpoint, options, handler)` 在作用域里运行客户端会话。需要显式持有连接时用 `dial`，需要先解析域名再连接时用 `dialHost`。 `dialHost` 的各候选地址共用一个截止时间。
- `listen` 和 `listener.accept()` 交付一次性资源槽。在后续操作中，将资源取到 `Listener(C)` 或 `TcpStream(C)`，再借用视图。Accept 结果的 `ticket.metadata` 是对端地址。监听端口设为 0 时，可以通过监听视图的 `localEndpoint()` 查询实际端口。用 `listener.connections()` 时，序列处理器借用连接直到该项确认。
- `net.resolve(host, port, .{ .allocator = allocator, .worker = &worker })` 返回地址交接槽。调用 `list.take()` 取走地址，使用结束后调用 `deinit()`。数字地址直接解析。正在执行的阻塞 DNS 查询结束前，取消或超时的最终完成可能延后。

## 收发报文

用 `bindDatagram` 获取套接字交接槽。通过 socket view 调用 `sendTo(bytes, peer)` 发送一条报文，或用 `recvFrom(buffer)` 读取一条。

`copied_len` 表示缓冲区中可用的字节数。`truncated` 表示报文超出缓冲区。零长度报文有效，未命名的 Unix 对端可以没有源地址。参见 [UDP 测试](../tests/async_io.zig)与 [Unix 报文测试](../tests/async_io_uring.zig)。

SQ/CQ 大小与提供缓冲区的支持条件见 [io_uring 后端](io_uring.zh-CN.md)。
