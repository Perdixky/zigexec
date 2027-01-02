# 快速开始

[English](getting_started.md) · **简体中文** · [文档目录](README.zh-CN.md)

以下步骤使用 Linux、Zig 0.18.0-dev.2015+515fccac4 和 zigexec v0.4.0。从旧版本升级时，先查阅[升级指南](migration.zh-CN.md)。

## 构建仓库

第一次运行可以关闭 TLS。这个示例只用线程池，无需创建 io_uring。

```sh
git clone --depth 1 --branch v0.4.0 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build run -Dtls=false
```

关闭 TLS 后可以直接构建示例。启用 TLS 时，构建脚本会按需获取锁定版本的 `translate_c`。

终端应打印 `3² + 4² + 5² = 50`。打开 [when_all.zig](../examples/when_all.zig)，按这个顺序读代码。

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

## 只使用执行核心

在上面的依赖配置中设置 `.core = true`，应用仍用 `@import("zigexec")`。非 Linux 目标默认选择核心。核心不导入 Linux I/O，也不要求链接 libc 或 OpenSSL。

在 zigexec 仓库运行下面两条命令。第一条在主机上运行核心测试，第二条将[模拟设备 sender](../tests/device_sender.zig) 编译为 Cortex-M4 目标文件。

```sh
zig build test -Dcore=true
zig build -Dtarget=thumb-freestanding-eabi -Dcpu=cortex_m4 -Doptimize=ReleaseSmall
```

示例的 `start` 登记一次读取并返回。调用方随后用 `device.finish` 模拟设备完成，结果经 receiver 传给 `then`。接入 DMA 或 FPGA 时，设备实现负责启动传输、处理完成通知和管理缓冲区寿命。裸机上可以直接连接并启动 operation。线程池和阻塞等待等功能仍需要目标平台支持。

## 运行第一个 sender

将应用入口替换为以下程序。在应用目录运行 `zig build run`，应打印 `42`。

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
