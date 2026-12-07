# 从 multishot recv 到 sequence sender，以及 256 连接时的吞吐差距

在 64 B、256 连接的 loopback 回显中，默认的 128 项内核完成队列（CQ）几乎一直是满的。99.95% 的 selected recv CQE 有数据却没有 F_MORE，应用平均每次回显都需要再提交一个 recv。保持 64 项提交队列（SQ）和用户态每轮最多收割 64 项，只把 CQ 调到 512 项，这一比例就降为零。五轮未插桩吞吐中位数从 334,916 升至 371,270 echo/s。

## 内核 CQ 容量和用户态收割批量可以分别验证

下表保留手写回调，消息和连接数相同。第 2、3、5 行各自只改变基准的一项设置。正数终止率来自独立插桩构建的三轮中位数，为正数、无 F_MORE 的 selected recv CQE 数除以所有 selected recv CQE 数。吞吐和 p99 独立测量五轮。

| 设置 | SQ | 内核 CQ | 每次最多取 CQE | echo/s | p99 µs | 正数终止率 |
|---|---:|---:|---:|---:|---:|---:|
| 默认 | 64 | 128 | 64 | 334,916 | 1,035 | 99.95% |
| 单独扩大 CQ | 64 | 512 | 64 | 371,270 | 853 | 0% |
| 单独扩大收割批量 | 64 | 128 | 128 | 371,720 | 984 | 0% |
| 调大 entries | 256 | 512 | 64 | 371,263 | 906 | 0% |
| 去掉首选的 ring setup flags | 64 | 128 | 64 | 333,523 | 1,031 | 未采集 |

默认配置的三轮采样中，收割前设置了 IORING_SQ_CQ_OVERFLOW 的循环占 99.94%，同时 CQ 的 dropped 计数增量和接收的 ENOBUFS 次数均为零。内核可以交付最后一份有效数据并结束该次 multishot。reactor 必须照常消费这份数据并重新提交接收。把 CQ 扩到 512 后，收割时平均已有约 478 个完成就绪，说明发送和接收的完成会成批堆积。在其他连接数下，32 和 64 连接均未测到正数终止，96 连接为 42.8%，128 连接为 50.0%。这些比例取决于流量和调度，不能直接作为别的服务的队列容量公式。

在支持内核 PMU 事件的那轮 perf stat 中，单独扩大 CQ 后，手写回调每次回显的用户态指令从 509 降至 314，用户态 cycles 从 213 降至 135，记在服务线程上的内核 cycles 从 14,914 降至 13,598。对照中只更改了 CQ 容量。内核各个函数对这 1,316 个 cycles 差额的贡献未分别测量。

## 三方使用相同 SQ 时的结果

每格均为五轮未插桩吞吐中位数，单位为 echo/s。两档的内核 CQ 分别为 128 和 512。各库保留自己的收割实现。libxev 最多取 128 个 CQE，zio 最多取 256 个，zigexec 最多取 64 个。libxev 的原适配器选 SQ=64，zio 的默认值为 256。

| SQ | zigexec 手写 multishot | libxev | zio |
|---:|---:|---:|---:|
| 64 | 339,237 | 351,366 | 349,385 |
| 256 | 374,766 | 388,271 | 347,945 |

相同 SQ=256 时，zigexec 手写回调比 zio 高 7.7%，比 libxev 低 3.5%。仅将 zigexec 的 CQ 扩容能解释与两个默认适配器的比较为什么会翻转。libxev 自身也受益于深队列，对齐配置后仍有余差。

## sequence 的成本和生命周期

新的接收序列为每项调用 setNext(item)。echo 将 item 接到已有的 sendAll，再将成功转为空值。写错误由 echo 保存并在连接结束时报告，next sender 用 stopped 请求结束迭代。发送完成并完成清理后，订阅才归还该项的缓冲区。后续 CQE 可以在此期间到达，订阅按 FIFO 保存这些缓冲区。终止 CQE、已提交的取消 CQE 和尚未结束的 item 都会限制订阅的退休时机。当前只支持 reactor 线程上的处理，以及静态 unstoppable 环境。[接收实现](../../src/backends/io_uring/recv_sequence.zig) · [echo 订阅者](../../examples/provided_echo.zig) · [stdexec 的 next_sender 约束](https://github.com/NVIDIA/stdexec/blob/0ff8f43f69b5f164556c6dcb9d45a47a8654a57c/include/exec/sequence_senders.hpp#L125-L130)

保持同一 SQ 容量、512 个 16 KiB 缓冲、相同收割批量。五轮交错对比的结果如下。

| SQ | 手写回调 echo/s | sequence echo/s | 吞吐变化 | 手写 / sequence 的 p99 µs |
|---:|---:|---:|---:|---:|
| 64 | 336,823 | 332,978 | −1.1% | 835 / 877 |
| 256 | 375,728 | 372,880 | −0.8% | 803 / 765 |

单独使用 perf stat 在 SQ=256 重测三轮。每项除以同一窗口完成的 echo 数后再取中位数；这组内核事件显示 not supported，只报告用户态计数。吞吐列是该组同场测量值。

| 实现 | 用户态指令/echo | 用户态 cycles/echo | echo/s |
|---|---:|---:|---:|
| zigexec sequence | 424 | 279 | 372,838 |
| zigexec 手写 multishot | 314 | 128 | 377,163 |
| zigexec 普通 recv/send 链 | 502 | 223 | 391,312 |
| libxev | 244 | 108 | 392,022 |
| zio | 1,188 | 633 | 356,239 |

在这组短消息负载上，普通的 zigexec 收发链与 libxev 的吞吐很接近。用户态指令较少的 multishot 回调没有拿到最高吞吐，单凭 sender 的开销无法解释剩余差额。

在 SQ=256、256 连接用 perf record 采样 cycles:u，每 100,003 个周期取一个样本。sequence 的 5,214 个样本中，submission.zig 占 28.1%，connect.zig 占 14.5%，receiver.zig 占 14.0%，recv_sequence.zig 占 9.4%。手写回调的 2,440 个样本中，50.3% 落在回调文件。libxev 的 2,182 个样本中，70.0% 落在适配器的 read 和 written。各比例为该进程用户态样本的份额。连接 next sender、转发完成以及通用发送链都是后续可独立做 A/B 的位置；这些采样不能把整个吞吐差换算成某一函数的成本。

## 环境、复核和范围

AMD Ryzen 5 7500F，Linux 7.4.0-rc5-2-cachyos-rc，单 reactor 固定 CPU 1，四个校验客户端使用 CPU 2–5，每连接只有一个未完成的应用层往返。未插桩吞吐每轮预热 0.6 秒、测 2 秒。perf stat 测 3 秒，perf record 测 5 秒，只覆盖服务线程。zigexec 和 zio 使用 Zig 0.17.0-dev.2127+e90365cd5，libxev 使用 Zig 0.16.0，均为 LLVM ReleaseFast、native。12 月 5 日的 PMU 窗口允许内核计数，12 月 6 日复测时 perf_event_paranoid 为 2。具体 CPU 成本只在同一批次内比较。

使用 Zig 0.17.1 复核通过 test、test-io、test-echo 和 test-echo-multishot。收到首项后同步返回 stopped 且对端保持打开的测试，验证了提前终止和外层恰好完成一次。回环测试覆盖重置、半关闭、并发客户端、慢客户端和实际 ENOBUFS。[协议测试](../../tests/recv_sequence.zig) · [逐轮原始数据、采样归因和实验脚本](2026-12-06-recv-sequence.json.gz)
