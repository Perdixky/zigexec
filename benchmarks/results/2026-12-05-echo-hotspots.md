# TCP echo 性能与热点 · 2026-12-05

64 B、32 连接时，zigexec 比 libxev 每次 echo 多执行约 204 条用户态指令，多用 65 个用户态 cycles。两者的内核 cycles 接近，三轮吞吐区间重叠。zio 的用户态指令约为 zigexec 的 2.7 倍，热点集中在注册 I/O、完成通知和任务调度。

## TCP loopback 吞吐与延迟

每格依次为千 echo/s 和 p99 RTT（µs），均取无 profiler 的三轮中位数。每连接只有一个在途请求。

| 消息 | 连接数 | zigexec | libxev | zio |
|---|---:|---:|---:|---:|
| 64 B | 1 | 91.0 / 14 | 89.3 / 15 | 89.7 / 15 |
| 64 B | 32 | 379.1 / 118 | 383.7 / 114 | 343.8 / 132 |
| 64 B | 256 | 350.5 / 970 | 342.0 / 1,105 | 340.6 / 1,011 |
| 4 KiB | 32 | 323.2 / 139 | 323.7 / 136 | 301.6 / 146 |

64 B、32 连接时，zigexec 的三轮吞吐范围为 359–383k，libxev 为 332–385k，zio 为 304–353k。256 连接时三者的吞吐范围均有重叠。

## 服务端 perf stat

64 B 消息。每轮先除以同期完成且校验成功的 echo 数，再取三轮中位数。事件的运行比例均为 100%。内核计数覆盖记入服务线程的内核执行。

| 连接数 | 实现 | 用户态指令/echo | 用户态 cycles/echo | 内核指令/echo | 内核 cycles/echo | 用户态分支预测失败/echo |
|---:|---|---:|---:|---:|---:|---:|
| 32 | zigexec | 456 | 189 | 12,135 | 12,939 | 0.65 |
| 32 | libxev | 252 | 124 | 12,117 | 12,936 | 0.78 |
| 32 | zio | 1,218 | 551 | 12,602 | 13,843 | 2.21 |
| 256 | zigexec | 450 | 234 | 14,155 | 13,963 | 0.24 |
| 256 | libxev | 286 | 157 | 14,179 | 14,327 | 0.31 |
| 256 | zio | 1,188 | 644 | 12,675 | 13,674 | 2.37 |

## 用户态 perf record

64 B、32 连接，每个服务采样 6 秒，cycles:u 固定周期为 100,003。按采样 IP 的 DWARF 最内层位置归类，每个样本只计一次。指令调度、内联和采样偏移都会影响具体源码行的归属。

| 实现 | 样本数 | 用户态热点 |
|---|---:|---|
| zigexec | 4,495 | SQE 填充所在的 submission.zig 22.8%，repeat.zig 20.2%，reactor 的 context.zig 14.3%，trampoline.zig 11.4%，io/sender.zig 8.9% |
| libxev | 2,931 | echo 适配器的 read/written 所在文件 71.5%，io_uring 后端 13.6% |
| zio | 11,389 | ev/loop.zig 23.6%，runtime.zig 22.3%，ev/completion.zig 13.1%，common.zig 12.2% |

zigexec 的 repeat 在异步完成后经 trampoline 启动下一次接收，在 start 和 completion 两端用原子交换交接所有权。zio 的叶函数中，Loop.addInternal 占 17.9%，Executor.scheduleTask 占 8.5%，Waiter.signal 占 6.2%。百分比的分母是各自服务端的用户态样本。

## 同一 zigexec reactor 的对照实验

保留原有 accept、16 KiB 客户端缓冲区、reactor 参数及客户端。64 B、32 连接，每组打乱顺序，取四轮中位数。两组各自复测原始版本。

| 组别 | 收发路径 | 用户态指令/echo | 用户态 cycles/echo | echo/s |
|---|---|---:|---:|---:|
| 收发链 | 原始 echo | 456 | 192.1 | 383,376 |
| 收发链 | 由 receiver 直接重启 recv/letValue/sendAll，取代外层 repeat/uponError | 402 | 187.9 | 383,842 |
| 收发链 | 复用一个 Request，在 recv/send 回调中处理短写并发起下一次接收 | 333 | 130.7 | 386,151 |
| SQE 填充 | 原始 echo | 456 | 193.2 | 383,020 |
| SQE 填充 | 保留完整操作链，按编译期 recv/send 类型填充本地快速路径的 SQE | 437 | 200.7 | 383,914 |

直接重启收发链每次少 54 条指令，用户态 cycles 约降 2%。手写回调进一步改变了操作状态的布局、构造和派发。相对原始版本，这些改变合计每次少 123 条指令、61 个用户态 cycles，吞吐提高约 0.7%。具体到每次原子交换的成本仍未单独测量。

单独特化 SQE 分发能少执行 19 条指令，但用户态 cycles 中位数升高约 4%，吞吐仅变化约 0.2%。采样集中在 submission.zig 并不能直接换算成消除类型分发的收益。

## 系统调用频率与批量大小

独立诊断构建在 Zig 的 io_uring_enter 或 zio 的 io_uring_enter2 包装处累计调用次数和 to_submit，在稳态窗口两端读取差值。两个负载下，三方每个 echo 均约有 2.00 个待提交 SQE。下表给出三轮中位数。

| 连接数 | 实现 | enter 调用/echo | 待提交 SQE/enter |
|---:|---|---:|---:|
| 32 | zigexec | 0.0626 | 32 |
| 32 | libxev | 0.0626 | 32 |
| 32 | zio | 0.0626 | 32 |
| 256 | zigexec | 0.0313 | 64 |
| 256 | libxev | 0.0469 | 43 |
| 256 | zio | 0.0273 | 73 |

32 连接时三方的系统调用频率几乎相同。256 连接时 zigexec 的批量比 libxev 大，zio 的批量又比 zigexec 大。这里统计的是提交给内核的参数。内核 TCP、软中断和唤醒各自的成本仍未分解。

## 环境与复核

AMD Ryzen 5 7500F，Linux 7.4.0-rc5-2-cachyos-rc，CPU governor 为 powersave。服务端固定在 CPU 1，客户端按连接数使用 CPU 2–5，与服务端位于不同物理核心。各服务分别运行，共用 C 回显校验客户端。所有实现和实验版都通过 1 MiB 分片传输、半关闭、并发客户端、RST 和重连校验。端到端测试每轮预热 0.5 秒、测 2 秒。perf stat 每轮预热 0.7 秒、测 3 秒，附加到所有服务线程，使用 FIFO 和 ACK 控制稳态窗口。perf_event_paranoid 为 1，tracefs 的 syscall tracepoint 不可读，因此使用独立插桩版本进行系统调用计数。

zigexec 基于 1099ed21 加测量时的工作区差异，补丁 SHA-256 为 9ee9852b346cd5ad05dc88a98f83a475a32d63bcbdb02276b21ae3e1955a99ff。结束前重新编译工作区源码，echo 的 .text 段逐字节一致。zio 固定在 b3475afa，libxev 固定在 9ce8e8e6。zigexec/zio 使用 Zig 0.17.0-dev.2127+e90365cd5，libxev 使用 0.16.0。三者均使用 LLVM ReleaseFast、native CPU。跨实现数字包含编译器和适配器差异。

同名 JSON 压缩包保存逐轮 PMU 计数、吞吐与延迟、符号归因、实验版源码及冻结补丁。本机 .bench-cache/profiles-2026-12-05-echo 目录保存 perf.data、CSV、日志和匹配的 ELF。
