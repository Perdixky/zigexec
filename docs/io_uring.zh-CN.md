# Linux 异步 I/O

[English](io_uring.md) · **简体中文** · [首页](../README.zh-CN.md)

可从[作用域 TCP echo 示例](../examples/async_echo.zig)和[文件 I/O 示例](../examples/io_uring.zig)开始。

```sh
zig build run-io
zig build run-async-echo -- 9000
zig build run-async-echo -- 9000 --multishot
```

## 资源与所有权

`net.withListener`、`net.withConnection`、`fs.withFile` 和 `fs.withDir` 将借用视图交给 handler，并在 handler 的 sender 完成后关闭资源。返回值须在该视图关闭后依然有效。在 `withDir` 中独立打开的文件可以交接给调用者。

需要显式所有权时，`listen`、`dial`、`dialHost`、`accept`、`bindDatagram` 和 `openFile` 会返回一次性交接槽。在稳定地址用 `.{}` 初始化 owner，在 `then` 等后续操作中调用 `ticket.take(&owner)`。该步骤之后，`syncWait` 可以返回普通值。未取走的资源会随 operation 清理而释放。

通过 `owner.view()` 借用已打开的 owner。运行 `owner.close()` 会拒绝新的借用、取消在途工作，并在收尾后关闭 fd。与裸 fd 互操作时使用 `adopt(ctx, fd)` 和 `release()`。释放 fd 前须等所有借用收尾。手动连接时参见[执行与所有权](lifetimes.zh-CN.md)。

## 网络与序列

- `net.Endpoint.parse(host, port)` 解析数字 IPv4、IPv6 和数字 IPv6 scope ID。Unix 地址使用 `unixPath` 或 `unixAbstract`。文件系统中的套接字路径由调用方维护。监听端口设为 0 时，用 `localEndpoint()` 查询实际地址。
- `net.serve` 管理监听器及连接会话。已有监听视图时使用 `serveOn`。 `max_connections` 限制活动会话数量。停止服务会等待其会话收尾，共享的 I/O context 仍可供其他服务使用。需要在会话报错时停止服务，可设置 `.session_errors = .fail_fast`。
- 将 `stream.chunks(.{})` 或 `listener.connections()` 传给 `seq.forEach`。每项 handler 返回一个 sender，等它完成且清理后才归还该项。Chunk slice 借用接收缓冲区，可以跨越应用层消息边界。
- 通过服务的 `provided_buffers` 或 chunks 的 `pool` 启用提供缓冲区的接收模式。池容量限制所有连接可排队的条目总数。 `private_buffer_limit` 限制 16 KiB 降级缓冲区的数量。handler 在其他调度器结束时，由 reactor 归还缓冲区。
- UDP 和 Unix 报文的 `recvFrom` 返回 `copied_len`、可选的 `peer` 和 `truncated`。空报文有效。 `sendTo` 每次发送一条报文。

## 文件、管道与字节传输

裸 fd 可以使用 `io.For(*Context)` 或 `io` 中的函数。 `readSome` 和 `writeSome` 可能只传输部分数据。 `readExact` 和 `recvExact` 在填满非空缓冲前遇到 EOF 时返回 `UnexpectedEof`。 `writeAll` 和 `sendAll` 持续写入直到发送整个 slice 或出错。出错或停止时，前缀数据可能已传输。

`FileView.readAt/writeAt` 使用显式偏移，视图的 `readSome/writeSome` 使用文件当前位置。 `DirView` 提供 `statAt`、`renameAt`、`unlinkAt` 和 `entries`。目录枚举使用 worker 和调用方提供的 scratch，条目名称在确认完成前有效。

`pipe.open(ctx, &reader, &writer, options)` 初始化两个稳定地址上的 owner。 `readable` 和 `writable` 报告就绪标志，后续操作仍可能返回 `WouldBlock`。 `io.copy` 使用调用方提供的 scratch，可通过 `max_bytes` 限制传输量。

## 定时器与阻塞任务

- `sleepFor`、`sleepUntil` 和 `time.Instant` 使用单调时钟。 `withTimeout` 从启动开始计算时长，`withDeadline` 使用绝对时间点。竞速会等待双方收尾，再返回 `error.TimedOut`、目标结果或 stopped。 `ticks` 报告计划时间和错过的周期数。
- `net.resolve` 直接解析数字地址，并把域名查询交给有界 `io.Worker`。用 `AddressList.take()` 取得地址所有权，用 `Addresses.deinit()` 释放地址。 `dialHost` 按顺序尝试地址，沿用同一截止时间。正在运行的阻塞查询可能延迟取消或超时的最终完成。
- `sync.Semaphore` 按 FIFO 分配许可。 `sync.Channel(T)` 以固定容量缓冲值，关闭后拒绝发送，接收端可继续取出已有值。成功返回空 optional 表示关闭后的通道已排空。

## 后端配置

Linux 内核须支持 io_uring，并允许进程使用它。后端会探测 `IORING_FEAT_NODROP` 和批量取消能力。提供缓冲区及 multishot 接收取决于内核能力。提交队列和完成队列分别用 `IoUring.Options.entries` 与 `completion_entries` 配置。

`context.getScheduler().schedule()` 将任务排入 reactor，`scheduleNop()` 提交内核 NOP。缓冲区和 fd 须存活到完成。 `shutdown()` 关闭提交入口并请求取消。 `deinit()` 会等待 reactor 退出，应在 reactor 之外调用。

`zig build test-io` 运行内核集成测试。 `zig build test-echo test-echo-multishot` 还需要 Python 3 和回环套接字权限。
