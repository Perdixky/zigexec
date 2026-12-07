# 性能基准

[项目首页](../README.zh-CN.md)

## 近期结果

| 测量 | 内容 |
|---|---|
| [2026-12-07 作用域 I/O](results/2026-12-07-scoped-io.md) | 所有权、取消开销与 TCP echo 对照 |
| [2026-12-06 异步 I/O](results/2026-12-06-async-io.md) | 原始与高层 echo 示例的单次接收、multishot 和 CQ 512 对照 |
| [2026-12-06 接收序列](results/2026-12-06-recv-sequence.md) | CQ 容量、`F_MORE` 和每次回显的提交量 |
| [2026-12-05 multishot](results/2026-12-05-multishot.md) | 提供缓冲区、队列压力和内核计数 |
| [历史结果](results/) | 按日期组织的报告、原始数据和图表 |

各报告记录自己的源码、编译器、内核和负载配置。跨版本比较时，以相同的消息大小、连接数、CPU 亲和性、SQ/CQ 和 socket 选项为准。

## 本地微基准

```sh
zig build bench -Doptimize=ReleaseFast -Dcpu=native
zig build bench -Doptimize=ReleaseFast -Dcpu=native -- io_uring
```

可用名称筛选项目，例如 `repeat_until/inline`。CPU 项无需创建 io_uring。 `io_uring/schedule_serial` 测试 reactor 任务队列，`io_uring/nop_serial` 测试内核 NOP；二者测量的路径不同。

## 复现跨库 TCP echo 对照

`build.py` 使用固定版本的比较依赖和编译器并写入 `.bench-cache/`。它仍要求历史对照使用的 Zig `0.17.0-dev.2127+e90365cd5`，可用 `--zig` 提供该编译器的路径。跨库构建还需要 Linux x86-64、Python 3.12+、Git、C 编译器和 `taskset`。

```sh
python3 benchmarks/build.py --zig /path/to/pinned/zig
python3 benchmarks/run.py --verify-only
python3 benchmarks/run.py --server-cpu 1 --client-cpus 2,3,4,5 --output /tmp/zigexec-echo.json
```

CPU 编号按本机可用物理核调整。 `run.py` 先验证分片、半关闭和并发连接，再使用原生负载器校验每次回显。吞吐计入完整回显，p99 是往返延迟。使用 `--libraries zigexec` 或 `--scenarios 64:1,262144:32` 缩小测量范围。硬件计数见 `python3 benchmarks/profile.py --help`。

较早的实现演进见 [2026-09-23 报告](PERFORMANCE.zh-CN.md)与 [stdexec 优化记录](STDEXEC.zh-CN.md)。
