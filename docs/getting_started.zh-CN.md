# 快速开始

[English](getting_started.md) · **简体中文** · [文档目录](README.zh-CN.md)

先运行仓库里的并行计算，再把 zigexec 加到自己的应用里。以下命令适用于 Linux、Zig 0.17.1 和 zigexec 开发版。如果使用 v0.2.0，请在尝试新的流水线写法前查阅[升级指南](migration.zh-CN.md)。

## 构建仓库

第一次运行可以关闭 TLS。这个示例只用线程池，无需创建 io_uring。

```sh
git clone --depth 1 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build --fetch=all
zig build run -Dtls=false
```

即使关闭 TLS，构建脚本在配置阶段仍会导入 `translate_c`。每个项目首次构建前都要预取全部依赖，避免找不到模块。

终端应打印 `3² + 4² + 5² = 50`。打开 [pipeline.zig](../examples/pipeline.zig)，按这个顺序读代码。

1. `startsOn(cpu)` 把每个平方运算交给线程池。
2. `whenAll` 等待三个分支，按传入顺序把结果交给 `Sum`。
3. `syncWait` 启动整条链，等清理完成再把结果交给调用者。

## 接入已有 Zig 项目

把你的应用和 `zigexec` 放在同一父目录下。在应用的 `build.zig.zon` 中，将下面一行加入 `.dependencies`。

```zig
.zigexec = .{ .path = "../zigexec" },
```

在应用的 `build.zig` 中，创建 `exe` 后导入模块。这里沿用应用的目标平台和优化选项。

```zig
const dep = b.dependency("zigexec", .{
    .target = target,
    .optimize = optimize,
    .tls = false,
});
exe.root_module.addImport("zigexec", dep.module("zigexec"));
```

要启用 TLS，去掉 `.tls = false` 并安装 OpenSSL 开发头文件。构建脚本使用 `ziglang/translate-c` 生成绑定。

## 运行第一个 sender

将应用入口替换为以下程序。在应用目录先运行一次 `zig build --fetch=all`，再运行 `zig build run`，应打印 `42`。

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

`just(21)` 提供一个 `i64`，`then` 把它交给 `double`。最后一行只会在成功时执行。

| 完成方式 | 代码如何处理 |
|---|---|
| 成功 | `result[0]` 取出成功元组的第一项。 |
| 错误 | `try` 把错误返回给调用方。 |
| 停止 | `syncWait` 返回 `null`，`orelse return` 提前退出。 |

## 运行 I/O 示例

回到 zigexec 目录，确认系统允许 [io_uring](io_uring.zh-CN.md)。

| 命令 | 预期行为 |
|---|---|
| `zig build run-io -Dtls=false` | `read 14 bytes: hello io_uring` |
| `zig build run-async-echo -Dtls=false -- 9000` | 在 `127.0.0.1:9000` 回显收到的字节。 |
| `zig build run-async-echo -Dtls=false -- 9000 --pooled` | 通过有界队列移交消息，复用缓冲区。 |
| `zig build run-async-echo -Dtls=false -- 9000 --multishot` | 使用内核提供缓冲区机制接收数据。 |

一次启动一种回显模式。在另一个终端运行 `nc 127.0.0.1 9000`，输入一行文字，检查返回内容。用 Ctrl+C 结束服务。

## 选择测试范围

- `zig build test -Dtls=false` 运行单元测试。
- `zig build test-all` 包含编译期诊断、真实 I/O 和 TLS 测试。还需 Python 3、OpenSSL 命令行工具和开发头文件。
- `zig build test-echo test-echo-multishot` 检查本机回环服务和缓冲区耗尽时的行为。

继续阅读[组合 sender](combinators.zh-CN.md)，或直接[构建 TCP 服务](networking.zh-CN.md)。
