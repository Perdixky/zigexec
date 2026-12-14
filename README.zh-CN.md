<p align="center">
  <a href="https://perdixky.github.io/zigexec/zh/"><img src="website/assets/mark.svg" alt="访问 zigexec 中文官网" width="180" height="162"></a>
</p>

# zigexec

[![Zig 0.17.1](https://img.shields.io/badge/Zig-0.17.1-e87a23?logo=zig&logoColor=white)](.zigversion)
[![MPL-2.0](https://img.shields.io/badge/license-MPL--2.0-78a629)](LICENSE)
[![官网部署状态](https://img.shields.io/github/actions/workflow/status/Perdixky/zigexec/pages.yml?branch=main&label=pages&logo=github)](https://github.com/Perdixky/zigexec/actions/workflows/pages.yml)
[![查看中文文档](https://img.shields.io/badge/view-documentation-007ec6)](https://perdixky.github.io/zigexec/zh/docs/)
[![最新发布版](https://img.shields.io/github/v/release/Perdixky/zigexec?color=7861cc)](https://github.com/Perdixky/zigexec/releases/latest)

**[进入官网 ↗](https://perdixky.github.io/zigexec/zh/)** · [API](https://perdixky.github.io/zigexec/zh/docs/reference/)　 / 　[English](README.md) · **简体中文**

**在 Zig 中组合并发任务和异步 I/O。** zigexec 面向 Linux。你可以用同一套 sender/receiver 接口调度线程池任务、设置超时、读写文件，或处理 TCP、UDP 和 Unix 套接字。

## 先运行一个例子

在 Linux 上使用 **Zig 0.17.1**。这个例子只需要线程池，可以关闭 TLS。

```sh
git clone --depth 1 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build --fetch=all
zig build run -Dtls=false
```

[示例](examples/pipeline.zig)把三个平方运算交给线程池，等结果到齐再相加。输出为

```text
3² + 4² + 5² = 50
```

## 执行从哪一行开始？

构造 sender 时只描述工作。下面的 `double` 在 `syncWait` 启动任务后才会运行。

```zig
const std = @import("std");
const ex = @import("zigexec");

fn double(value: i64) i64 {
    return value * 2;
}

pub fn main() !void {
    const work = ex.just(21).then(double, .{});
    const result = (try work.syncWait(.{})) orelse return;
    std.debug.print("{d}\n", .{result[0]});
}
```

程序打印 `42`。`try` 传递错误，`orelse` 处理停止，成功时从元组的第一项取值。参见[接入项目](docs/getting_started.zh-CN.md)。

## 串联流水线

在 v0.2.0 之后的开发版中，按执行顺序串联各个阶段。复用上面的 `double`，就能在分批前把每项乘以 `2`。

```zig
const first_five = ex.pipe.take(5).chunk(3);
const doubled = ex.pipe.take(5).through(double, .{}).chunk(3);
```

`through` 和 `then` 一样，先传[函数或结构体类型，再传捕获值](docs/combinators.zh-CN.md#函数与回调结构体)。完整示例见[数据流水线](docs/pipelines.zh-CN.md)，旧代码的改法见[升级指南](docs/migration.zh-CN.md)。

## 按任务查文档

| 我想做什么 | 从哪里开始 |
|---|---|
| 并行计算、等待最快的结果 | [组合 sender](docs/combinators.zh-CN.md) · [定时与限流](docs/coordination.zh-CN.md) |
| 逐批处理输入，向有界队列移交消息 | [数据流水线](docs/pipelines.zh-CN.md) · [所有权与取消](docs/lifetimes.zh-CN.md) |
| 启动 TCP 回显服务或读写文件 | [网络](docs/networking.zh-CN.md) · [文件与管道](docs/files.zh-CN.md) |
| 查询类型、排查内核错误 | [API 索引](docs/reference.zh-CN.md) · [io_uring](docs/io_uring.zh-CN.md) |

**从 0.1 升级**　`ex.sender` 仍可用。新版推荐 `ex.pipeline`，唯一所有权句柄需通过 `sendOwned(&item)` 移交。参见[升级指南](docs/migration.zh-CN.md)和[缓冲池实测](benchmarks/results/2026-12-12-owned-pipeline.md)。

## 验证环境

`zig build test -Dtls=false` 可运行基础测试。默认 TLS 构建需要 OpenSSL 开发头文件。完整的 `zig build test-all` 还要求系统允许 io_uring，并安装 Python 3 和 OpenSSL 命令行工具。

[全部文档](docs/README.zh-CN.md) · [Mozilla Public License 2.0](LICENSE)
