# Linux 异步 I/O

`zigexec` 导出 `io`、`net`、`fs`、`pipe`、`time`、`seq` 和 `sync`。I/O sender 可组合并在 `start` 时提交。可用以下命令运行 TCP 示例。

```sh
zig build run-async-echo -- 9000
zig build run-async-echo -- 9000 --multishot
```

[示例](../examples/async_echo.zig) 使用 `withListener`、`serveOn`、`stream.chunks` 和 `seq.forEach`。如果无需事先查询监听地址，可以直接调用 `net.serve(ctx, endpoint, options, handler)`。在 service 外使用 stop token 来停止接收新连接和当前会话。共享的 I/O context 可继续处理其他服务。

## 句柄和借用

- 用 `net.withListener`、`net.withConnection`、`fs.withFile` 或 `fs.withDir` 时，回调接收一个 view 并返回代表整段业务的 sender。返回值应在句柄关闭后仍然有效。业务失败保留其错误，业务成功时可返回关闭错误。
- `listen`、`dial`、`dialHost`、`accept`、`bindDatagram` 和 `openFile` 的完成值持有一次性交接槽。在 `then` 等 continuation 中调用 `ticket.take(&owner)`，可以取得 fd。结果槽的生命周期由 operation 管理。直接用 `syncWait` 返回槽会触发编译诊断。竞速中被丢弃的槽会释放句柄。使用 `connectInto` 手动管理 operation 时，在消费完成值后、释放 operation 存储前运行 `cleanupOperation`。
- 在稳定地址用 `.{}` 初始化 owner，再调用 `take` 或 `owner.adopt(ctx, fd)`。通过 `owner.view()` 借用句柄。`owner.close()` 是 sender，会拒绝新的借用、请求停止在途 I/O、等待退休，再关闭 fd。`owner.release()` 可在无在途借用时将裸 fd 交给调用方。
- `Endpoint.parse(host, port)` 解析数字 IPv4、IPv6 和数字 IPv6 scope ID，端口使用主机字节序。`Endpoint.unixPath` 和 `Endpoint.unixAbstract` 构造 Unix 地址。文件系统中的 Unix 套接字路径由调用方维护。`listener.view().localEndpoint()` 可查询端口 0 实际分配的地址。
- UDP 和 Unix datagram 的 `recvFrom` 返回 `copied_len`、可选 `peer` 和 `truncated`。未绑定地址的 Unix 对端可能没有源地址。零字节报文是正常值。`sendTo` 一次发送一条报文。

## 传输、序列和时间

- 原有 `io.For(*Context)` 和裸 fd 函数可继续使用。`readExact` 和 `recvExact` 在非空缓冲未填满时遇到 EOF 会报告 `UnexpectedEof`。`writeAll` 和 `sendAll` 累计短写，零进展报 `WriteZero`。错误或停止时，已传输的前缀可能保留。
- `FileView.readAt/writeAt` 使用显式位置，`readSome/writeSome` 使用文件当前位置。`DirView` 提供 `statAt/renameAt/unlinkAt` 和 `entries`。枚举使用调用方提供的 scratch 与 `io.Worker`，条目名称有效到确认完成。
- `pipe.open(ctx, &reader, &writer, options)` 在两个稳定 owner 中创建管道端。`readable/writable` 返回就绪标志，后续操作仍可得到 `WouldBlock`。`io.copy` 使用借用的 scratch，可以限制最多读取和写出的字节数。
- `seq.forEach` 等业务 sender 完成并清理后才确认当前条目。处理器可以迁移到其他 scheduler。提供缓冲区的接收序列会将归还动作发回 reactor。`chunks(.{})` 默认使用单次接收；可通过 service 的 `provided_buffers` 或 chunk 的 `pool` 使用共享池。所有连接总共最多持有池配置的条目数。私有降级缓冲区为每个启用的连接 16 KiB，其数量可用 `private_buffer_limit` 限制。库管理的池默认使用 `max_connections` 作为上限。CQ 容量可通过 `IoUring.Options.completion_entries` 设置。
- `time.Instant` 使用单调时钟。`withTimeout` 在 start 时计算截止时间，和 `withDeadline` 一样排空计时器与目标后才完成。超时返回 `TimedOut`，父令牌赢得竞速时发出 stopped。`ticks` 报告计划时间与错过的周期数。

## 有界后台工作和同步

- `net.resolve(host, port, options)` 将域名查询交给 `io.Worker`，数字地址直接解析。每个运行中的域名查询最多使用一个辅助线程，worker 同时消费结果队列。用 `AddressList.take` 取出分配结果，完成使用后调用 `Addresses.deinit`。`dialHost` 按地址顺序尝试并沿用同一截止时间。已运行的阻塞查询在系统调用返回后才完成，因此停止或截止时间到达后仍须保留输入。
- `io.Worker.init(allocator, threads, capacity)` 的容量包括排队与正在运行的任务。任务过多时返回 `WorkerQueueFull`。目录枚举和 DNS 可使用不同的 worker。
- `sync.Semaphore` 等待 FIFO 许可，取消会摘除等待节点。`sync.Channel(T)` 是有界 FIFO。关闭后拒绝发送，接收可继续取出已缓冲的值，清空后成功返回空 optional。销毁前先停止生产并排空通道。
