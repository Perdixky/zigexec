# io_uring multishot recv 与 provided buffer ring 的 TCP 回显实测

256 KiB、32 连接、两端开启 TCP_NODELAY 时，原有 sender 链、共享池单次 recv、共享池 multishot recv 的吞吐中位数分别为 12,235、11,425、12,968 echo/s。multishot 比原实现高 6.0%，比共享池单次 recv 高 13.5%。64 B、256 连接时，multishot 比原实现低 3.4%。所有吞吐的分母都是客户端收到并校验完整回显的一次往返。

## 接收和缓冲区的生命周期

liburing 手册给出的首个内核版本为 Linux 5.19（注册 provided buffer ring）和 Linux 6.0（multishot recv）。本次使用普通的、整块交付的 buffer ring，在 Linux 7.4.0-rc5 上实测。[缓冲环注册](https://github.com/axboe/liburing/blob/master/man/io_uring_register_buf_ring.3) · [multishot recv](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3)

每个连接只启动一次外层 operation。内核返回带 F_MORE 的 CQE 时，reactor 把所选缓冲区交给连接，同时保留原接收 Request。最后一个 CQE 和已提交的单次取消 CQE 到齐后，才能重新初始化这个地址。发送使用另一个稳定地址，因此接收与发送可以重叠。每个连接按 FIFO 串行发送，短写继续发送剩余字节，最后一次发送完成时才将该 ID 还给环。半关闭会等待读到的数据全部发出，再完成外层 receiver。

默认共享池为每个服务分配 512 × 16 KiB，即 8 MiB 数据空间，另有环和队列元数据。遇到 ENOBUFS 时，连接先发完自己已经排队的数据，再用按需分配的 16 KiB 私有缓冲区做一次普通 recv，发完后重试共享池。私有缓冲区保留到连接结束。这让共享池被慢读方占完时其他连接仍可收发。当前外层 sender 只接入 echo 服务已有的 unstoppable receiver。

## 同一 reactor 的端到端对照

三个模式共用 accept、reactor 和负载客户端。单次 recv 与 multishot 还共用连接状态、缓冲池和发送代码。短消息与大消息各五轮，轮内随机打乱模式，每轮预热 0.6 秒、测量 2 秒。服务端 SQ 256，CQ 每次最多取 64 项。每条连接一次只保留一个应用层往返。表格中的两个数依次为五轮吞吐中位数（echo/s）和各轮 p99 的中位数（µs）。

| 消息 | 连接 | 服务端 TCP_NODELAY | 原有 sender 链 | 共享池单次 recv | 共享池 multishot |
|---|---:|---|---:|---:|---:|
| 64 B | 1 | 关 | 90,045 / 16 | 89,194 / 16 | 88,166 / 16 |
| 64 B | 32 | 关 | 379,673 / 119 | 372,560 / 122 | 380,704 / 120 |
| 64 B | 256 | 关 | 382,730 / 901 | 372,259 / 899 | 369,567 / 928 |
| 4 KiB | 256 | 关 | 323,807 / 1,024 | 316,885 / 1,098 | 314,896 / 1,037 |
| 256 KiB | 1 | 关 | 29 / 41,995 | 28 / 41,984 | 135 / 41,123 |
| 256 KiB | 32 | 关 | 1,158 / 42,038 | 1,282 / 42,022 | 1,431 / 42,086 |
| 256 KiB | 1 | 开 | 9,235 / 135 | 9,179 / 139 | 9,545 / 127 |
| 256 KiB | 32 | 开 | 12,235 / 3,429 | 11,425 / 3,654 | 12,968 / 2,937 |

客户端始终开启 TCP_NODELAY。256 KiB 至少需要 16 次 16 KiB 接收。服务端使用默认 TCP 设置时，三个模式的 p99 都在 41–42 ms。统一开启 TCP_NODELAY 后，单连接的 p99 降至 127–139 µs。这里测到了 socket 选项的影响，具体哪个往返触发了 TCP 定时器还需要包级证据。32 连接开启该选项时，multishot 五轮都快于共享池单次 recv，四轮快于原实现。两套独立开启 NODELAY 的构建都观察到了吞吐改善。表格使用最终 CLI 构建。

## 每次回显的 SQE、系统调用和 CPU 成本

64 B，服务端 SQ 256。perf stat 附加到服务所有线程，预热 0.6 秒后以 FIFO 开关 3 秒稳态窗口。先按本轮客户端校验成功的回显数归一化，再取三轮中位数。enter 与 SQE 列来自另行编译的诊断版本，记录进入 io_uring_enter 的次数及其 to_submit 参数，按 2 秒稳态窗口取三轮中位数。

| 连接 | 接收模式 | SQE/echo | enter/echo | SQE/enter | 用户态指令/echo | 用户态 cycles/echo | 内核 cycles/echo |
|---:|---|---:|---:|---:|---:|---:|---:|
| 32 | 单次 | 2.000 | 0.0627 | 31.9 | 513 | 187 | 13,418 |
| 32 | multishot | 1.000 | 0.0315 | 31.8 | 314 | 108 | 13,198 |
| 256 | 单次 | 2.001 | 0.0313 | 64.0 | 507 | 209 | 13,409 |
| 256 | multishot | 1.000 | 0.0313 | 32.0 | 314 | 132 | 13,622 |

32 连接时，省去重复提交 recv 同时省掉约一半 enter 调用。256 连接时，每轮 enter 平均提交的 SQE 从 64 降到 32，每次回显的 enter 次数持平。后者与当前一次最多收割 64 个 CQE 的行为相符。内核 cycles 仅覆盖计入服务线程的内核执行。此处只对用户态做了函数级采样。

perf record 以 cycles:u 每 100,003 个周期采样一次，稳态 5 秒。按 ELF 的 DWARF 最内层函数归因。32 连接时单次 recv 共 3,451 个样本，其中 submission.prepare 占 33.3%。multishot 共 2,008 个样本，prepare 占 8.5%，发送完成 SessionItem.sent 占 22.6%，reactor 的 run 占 17.1%，缓冲区交付 SessionItem.selected 占 16.9%。256 连接时 prepare 的占比由 34.5% 降到 9.3%。这些占比的分母是各自的用户态样本。

## 与 libxev、zio 的小包对照

另行交错运行三轮 64 B 回显。zigexec 使用最终二进制及默认的 64 个 SQ 项，libxev 和 zio 使用仓库基准各自的适配器及原设置。固定服务端 CPU 和客户端工作分配，服务端保留默认 TCP 设置。此组与上表的 SQ 配置不同。每格为 echo/s 和 p99 µs 的中位数。

| 连接 | zigexec multishot | libxev | zio |
|---:|---:|---:|---:|
| 32 | 376,998 / 121 | 379,678 / 118 | 346,653 / 131 |
| 256 | 331,811 / 1,041 | 357,640 / 836 | 344,505 / 969 |

32 连接时 zigexec 与 libxev 的吞吐区间重叠。256 连接时，本轮 zigexec 默认配置的三次吞吐都低于另外两者。libxev 使用 Zig 0.16.0 与提交 9ce8e8e6，zio 使用 Zig 0.17.0-dev.2127+e90365cd5 与提交 b3475afa。跨实现的差别还包括适配器、事件循环和编译器。

## 环境和复核

AMD Ryzen 5 7500F，Linux 7.4.0-rc5-2-cachyos-rc，powersave governor，perf 7.3.7，perf_event_paranoid=1。zigexec 基于 1099ed21 及测量时的工作区修改，使用 Zig 0.17.0-dev.2127+e90365cd5、LLVM ReleaseFast、native CPU。服务端固定在 CPU 1，客户端使用 CPU 2–5。测量适用于本机 loopback。Linux 6.0 的最低版本来自上游手册。

```sh
zig build test test-io test-echo test-echo-multishot
zig build run-echo -Doptimize=ReleaseFast -- 9000 --multishot --entries 256 --buffers 512 --tcp-nodelay
```

回归覆盖逐字节校验、EOF、半关闭、连接重置、32 个并发客户端和 --once 排空。缓冲耗尽测试将 SQ 设为 2、缓冲设为 1，断言服务端实际记录 ENOBUFS，并验证 16,449,536 字节完整回显。慢读方停止读时另一个连接仍能完成往返。

同名 JSON 压缩包包含逐轮吞吐和延迟、PMU 原始事件与运行比率、按符号归类的采样、enter 计数、二进制校验值及基准脚本。只采用户态的 perf.data 保存在本机 .bench-cache/multishot/perf 中。[逐轮数据](2026-12-05-multishot.json.gz)
