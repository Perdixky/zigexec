# 性能基准

[项目首页](../README.zh-CN.md)

## 近期结果

| 测量 | 内容 |
|---|---|
| [2027-01-01 与 libxev 对齐的 TCP 回显](results/2027-01-01-libxev.md) | 同等连接配额、收发缓冲区生命周期和会话取消，分别测量正常流量、重置恢复和批量取消 |
| [2026-12-30 调用线程驱动 io_uring](results/2026-12-30-caller-driven.md) | 单次等待、长链和 TCP 回显与专用线程的对照 |
| [2026-12-18 Zig master TCP echo](results/2026-12-18-zig18-echo.md) | Zig 0.18 master LLVM 构建与 libxev、zio 的交错回显测试，含构建器与依赖版本 |
| [2026-12-16 异步作用域](results/2026-12-16-scopes.md) | 作用域启动、等待、分配量及 TCP 回显对照 |
| [2026-12-12 消息缓冲池](results/2026-12-12-owned-pipeline.md) | 串行、逐条分配和池化排队在突发请求与慢读者下的吞吐、延迟和存储开销 |
| [2026-12-10 消息流水线](results/2026-12-10-sender-pipeline.md) | 单个在途请求下的串行与排队回显 |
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

可用名称筛选项目，例如 `repeat_until/inline`。CPU 项无需创建 io_uring。`io_uring/schedule_serial` 测试 reactor 任务队列。`io_uring/nop_sync_wait` 每个内核 NOP 都调用一次 `syncWait`，`io_uring/nop_serial` 在整条 NOP 链外只调用一次。

## 异步作用域

```sh
zig build bench -Doptimize=ReleaseFast -Dcpu=native -Dtls=false -- scope/
zig build bench -Doptimize=ReleaseFast -Dcpu=native -Dtls=false -- queue/
```

[作用域基准](micro.zig)统计单次分配量和 ns/op，预热后取七轮中位数。`spawn` 与 `let_spawn` 在一个作用域内批量启动同步完成的任务，最后统一等待。`future_wait` 还包括每次获取结果的 `syncWait`。`let_empty_wait` 每轮新建空作用域并等待。输出中的 operation 大小和分配字节分开统计。这些数字反映启动与清理成本，网络吞吐需要单独测量。

## 与 libxev 对齐的明文 TCP 回显

```sh
python3 benchmarks/build.py --libxev-pair
python3 benchmarks/run.py --libxev-pair --verify-only
python3 benchmarks/run.py --libxev-pair --server-cpu 1 --client-cpus 2,3,4,5 --seconds 1.5 --warmup 0.5 --repetitions 6 --seed 20270101 --scenarios 64:1,64:32,64:256,4096:1,4096:32,4096:256,16384:32,262144:32 --output .bench-cache/paired-echo.json
python3 benchmarks/echo_lifecycle.py --server-cpu 1 --client-cpu 2 --rounds 24 --output .bench-cache/paired-lifecycle.csv
```

两端都在一个固定的物理核上驱动一个 io_uring，使用 LLVM、ReleaseFast、native、libc 和每次接收独立持有的 16 KiB 缓冲区。固定的 libxev 版本使用 Zig 0.16.0，zigexec 使用项目指定的 Zig。按本机拓扑选择互非 SMT 兄弟的服务端和客户端 CPU。构建会更新 `.bench-cache/build.json` 和基准程序。如果需要 zio，再运行下方完整构建。

比较 `zigexec-flags0` 与 `libxev` 时两端都用零标志创建 ring。`zigexec` 行保留默认 ring 配置。两端都开启 TCP_NODELAY，限制 256 个活跃会话，使用 512 的 backlog 和 64 个提交槽。每组跑 6 轮可覆盖三种配置的全部执行顺序。每轮结束后再建立一个连接触发正常退出，清理失败或输出意外错误会终止测试。

计时前，两端都要通过分片、半关闭、连接重置、配额恢复、在途读取消和自行退出检查。`--sessions N --cancel-on-last` 让最后一次接入触发会话组取消。`echo_lifecycle.py` 单独测量从重置到下一连接完成回显、从触发连接开始到所有原有连接收到 EOF 的时间。两项包含本地网络和客户端开销。

## 复现跨库 TCP echo 对照

`build.py` 使用固定版本的比较依赖和编译器并写入 `.bench-cache/`。当前构建使用 `.zigversion` 中的 Zig，可用 `--zig` 指定路径。测试其他版本或 master 时，显式添加 `--allow-zig-version-mismatch`。默认仍校验固定版本，结果清单会记录实际编译器版本。若某个对照库尚不支持所选 Zig，可用 `--zig-zio` 单独选择 zio 的编译器。历史结果保留对应提交、编译器和构建参数。跨库构建还需要 Linux x86-64、Python 3.12+、Git、C 编译器和 `taskset`。

```sh
python3 benchmarks/build.py --zig /path/to/pinned/zig --zig-zio /path/to/zig-0.17.1/zig
python3 benchmarks/run.py --verify-only
python3 benchmarks/run.py --server-cpu 1 --client-cpus 2,3,4,5 --output /tmp/zigexec-echo.json
```

CPU 编号按本机可用物理核调整。 `run.py` 先验证分片、半关闭和并发连接，再使用原生负载器校验每次回显。吞吐计入完整回显，p99 是往返延迟。使用 `--libraries zigexec` 或 `--scenarios 64:1,262144:32` 缩小测量范围。硬件计数见 `python3 benchmarks/profile.py --help`。

较早的实现演进见 [2026-09-23 报告](PERFORMANCE.zh-CN.md)与 [stdexec 优化记录](STDEXEC.zh-CN.md)。

单独测明文字节流时，可用 `--libraries zigexec --scenarios 64:32 --server-arg=--fixed-files --server-arg=33` 为监听套接字和 32 条长连接预留固定文件表。只给一个槽时，本示例的监听套接字先注册，接入的连接使用普通 fd。默认不建表。测量阶段使用已建立的连接，不能用这个对照推算短连接的注册成本。

### 网络 API 切换对照

```sh
python3 benchmarks/build.py --zigexec-only --baseline-ref 8034378
python3 benchmarks/run.py --libraries baseline,zigexec --server-arg=--tcp-nodelay --scenarios 64:1,64:32,64:256,4096:1,4096:32,4096:256,262144:1,262144:32,262144:256
python3 benchmarks/run.py --libraries baseline,zigexec --server-arg=--tcp-nodelay --framed --scenarios 64:32,4096:32,262144:32
```

`--framed` 在客户端按同一线协议向两版发送大端长度前缀。新服务解码并重编码，旧服务回显原始字节。历史源码布局或后端消融脚本从各报告对应的 Git 提交运行。

[网络 API 切换验收数据](results/2026-12-07-network-api.md)包含旧手写服务、旧结构化服务、新消息服务及 TLS 的对照。

## 串行、排队和池化回显

```sh
python3 benchmarks/build.py --zigexec-only
python3 benchmarks/run.py --pipeline-compare --framed --scenarios 4096:32 --inflight 16 --output /tmp/pipeline-echo.json
```

`--pipeline-compare` 使用同一可执行文件交错测量串行收发、直接移交帧的排队模式（`--queued`）和共享缓冲池排队（`--pooled`）。三者都用 `std.heap.c_allocator` 作为底层分配器。两种队列模式都直接移交 `OwnedReceive`，省去入队前的消息副本。`--pooled` 对 I/O 上下文、队列和会话环境使用 `pool.allocator()`。报告统计底层分配请求次数，池内复用不增加计数，分配次数也不等于系统调用次数。报告还包含吞吐、服务端分配器的存活字节峰值和单个会话队列的条数峰值。分配指标覆盖启动、预热、测量和退出，包含用于读取进程统计的一个空闲会话。

`--inflight N` 让每条连接一次提交 N 条请求，收齐后再发送下一批，默认值为 1。延迟从整批提交时算到每条回复收齐。`--read-delay-us N` 让客户端每收完一条回复就请求暂停 N 微秒，启用时每个客户端 CPU 最多处理一条连接。服务端队列默认容量为 64，可用 `--server-arg=--queue-capacity --server-arg=1` 改为 1。参见[负载配置与实测结果](results/2026-12-12-owned-pipeline.md)。
