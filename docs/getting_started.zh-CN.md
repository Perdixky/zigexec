# 快速开始

[English](getting_started.md) · **简体中文** · [文档目录](README.zh-CN.md)

## 构建仓库

本页示例在 Linux 和 Zig 0.17.1 上验证过。内部阻塞同步使用 Zig 标准库。文件和网络示例还需要系统允许使用 io_uring。

TLS 构建需要 OpenSSL 开发头文件，由 `ziglang/translate-c` 的 Zig 0.17 分支生成绑定。纯明文构建可用 `-Dtls=false`。`zig build test-tls` 还需要 OpenSSL CLI 和 Python 3。

```sh
git clone --branch v0.2.0 --depth 1 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build run
```

并行示例会输出 `3² + 4² + 5² = 50`。用 `zig build test` 运行单元测试，或用 `zig build test-all` 加上编译期诊断与内核 I/O 测试。遇到内核或沙箱限制时，参见 [io_uring 后端](io_uring.zh-CN.md)。

## 接入已有 Zig 项目

将应用与 zigexec 并排检出，在应用的 `build.zig.zon` 中向 `.dependencies` 加入下面的条目。

```zig
.zigexec = .{ .path = "../zigexec" },
```

在应用的 `build.zig` 中传入与可执行文件相同的 target 和 optimize。

```zig
const dep = b.dependency("zigexec", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigexec", dep.module("zigexec"));
```

## 运行第一个 sender

把下面代码用作程序入口，运行后会输出 `42`。

```zig
const std = @import("std");
const ex = @import("zigexec");

const Double = struct {
    pub fn call(_: @This(), value: i64) i64 {
        return value * 2;
    }
};

pub fn main() !void {
    const result = (try ex.just(21).then(Double, .{}).syncWait(.{})) orelse return;
    std.debug.print("{d}\n", .{result[0]}); // 42
}
```

`just(21)` 提供一个 `i64`，`then(Double, .{})` 用它计算下游结果。 `syncWait` 启动流水线并等到清理结束。 `try` 处理错误，`orelse` 处理 stopped，成功时取元组的第一个字段。

## 运行 I/O 示例

| 命令 | 可以观察到的行为 |
|---|---|
| `zig build run-io` | 写入匿名文件，再按写入的字节数精确读回。 |
| `zig build run-async-echo -- 9000` | 在回环地址上回显 TCP 字节，由作用域管理连接。 |
| `zig build run-async-echo -- 9000 --multishot` | 在相同服务中使用提供缓冲区的接收方式。 |

在另一个终端执行 `nc 127.0.0.1 9000`，输入一行即可看到回显。在服务端终端按 Ctrl+C 退出示例。应用内通过 token 协作式停止服务的方式见[网络指南](networking.zh-CN.md)。

接下来可以阅读 [Sender 组合](combinators.zh-CN.md)或直接上手[网络服务](networking.zh-CN.md)。
