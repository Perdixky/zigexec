<p align="center">
  <a href="https://perdixky.github.io/zigexec/zh/"><img src="website/assets/mark.svg" alt="访问 zigexec 中文官网" width="180" height="162"></a>
</p>

# zigexec

[![Zig 0.18 dev](https://img.shields.io/badge/Zig-0.18%20dev-e87a23?logo=zig&logoColor=white)](.zigversion)
[![MPL-2.0](https://img.shields.io/badge/license-MPL--2.0-78a629)](LICENSE)
[![官网部署状态](https://img.shields.io/github/actions/workflow/status/Perdixky/zigexec/pages.yml?branch=main&label=pages&logo=github)](https://github.com/Perdixky/zigexec/actions/workflows/pages.yml)
[![查看中文文档](https://img.shields.io/badge/view-documentation-007ec6)](https://perdixky.github.io/zigexec/zh/docs/)
[![最新发布版](https://img.shields.io/github/v/release/Perdixky/zigexec?color=7861cc)](https://github.com/Perdixky/zigexec/releases/latest)

**[进入官网 ↗](https://perdixky.github.io/zigexec/zh/)** · [API](https://perdixky.github.io/zigexec/zh/docs/reference/) · [English](README.md)

**在 Zig 中组合并发任务和异步 I/O。** zigexec 的 sender/receiver 核心可以独立使用。Linux 版还提供定时器、文件读写和 TCP、UDP、Unix 套接字等异步操作。可用 [`-Dcore=true`](docs/getting_started.zh-CN.md#只使用执行核心) 单独构建核心。

## 先运行一个例子

在 Linux 上使用 **Zig 0.18.0-dev.2015+515fccac4**。这个例子只需要线程池，可以关闭 TLS。

```sh
git clone --depth 1 --branch v0.4.0 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build run -Dtls=false
```

[示例](examples/when_all.zig)把三个平方运算交给线程池，等结果到齐再相加。输出为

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

## 用作用域管理并发任务

[回显服务器](examples/async_echo.zig) 每轮先取得许可，再接受一个连接。每个连接独立收发。最后一个会话清理完毕，监听器才会关闭。

```zig
_ = try pc.listen(context, options.listen)
    .letValue(Serve, .{ .loop = AcceptLoop{
        .permits = &permits,
        .remaining = &remaining,
        .cancel_on_last = options.cancel_on_last,
        .pool = pool,
        .echo_args = echo_args,
    } })
    .syncWait(env);
```

## 按任务查文档

| 我想做什么 | 从哪里开始 |
|---|---|
| 并行计算、等待最快的结果 | [组合 sender](docs/combinators.zh-CN.md) · [定时与限流](docs/coordination.zh-CN.md) |
| 动态启动任务，限制排队数量 | [异步作用域](docs/scopes.zh-CN.md) · [通道](docs/coordination.zh-CN.md) |
| 启动 TCP 回显服务或读写文件 | [网络](docs/networking.zh-CN.md) · [文件与管道](docs/files.zh-CN.md) |
| 查询类型、排查内核错误 | [API 索引](docs/reference.zh-CN.md) · [io_uring](docs/io_uring.zh-CN.md) |

**从 0.3 升级**　请先查看[升级指南](docs/migration.zh-CN.md)，了解 io_uring 事件循环、自定义 sender 和操作清理接口的变化。

## 验证环境

`zig build test -Dtls=false` 可运行基础测试。默认 TLS 构建需要 OpenSSL 开发头文件。完整的 `zig build test-all` 还要求系统允许 io_uring，并安装 Python 3 和 OpenSSL 命令行工具。

[全部文档](docs/README.zh-CN.md) · [Mozilla Public License 2.0](LICENSE)
