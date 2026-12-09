# zigexec

[English](README.md) · **简体中文**

面向 Linux 的 Zig sender/receiver 执行库和异步 I/O 库。线程池任务、定时器、文件以及 TCP、UDP 和 Unix 套接字使用同一套组合接口。

## 快速开始

使用仓库已验证的 Zig 0.17.1。

TLS 构建需要 OpenSSL 开发头文件，由 `ziglang/translate-c` 的 Zig 0.17 分支生成绑定。纯明文构建可用 `-Dtls=false`。`zig build test-tls` 还需要 OpenSSL CLI 和 Python 3。

```sh
zig build run                     # 运行并行任务示例
zig build test                    # 运行单元测试
zig build run-async-echo -- 9000    # 在 127.0.0.1:9000 启动 TCP echo
```

Sender 描述待执行的工作，由 `syncWait` 等消费者启动。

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

在其他项目里使用本地 checkout 时，先将 `.zigexec = .{ .path = "../zigexec" }` 加入该项目 `build.zig.zon` 的 `.dependencies`，再在 `build.zig` 中为可执行模块添加导入。

```zig
const dep = b.dependency("zigexec", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigexec", dep.module("zigexec"));
```

## 文档

[文档目录](docs/README.zh-CN.md)按入门、异步 I/O 实战和接口参考组织。

- [快速开始](docs/getting_started.zh-CN.md)说明如何接入 Zig 项目并运行示例。
- [网络指南](docs/networking.zh-CN.md)提供 TCP echo、套接字和域名解析的用法。
- [API 索引](docs/reference.zh-CN.md)按命名空间列出入口，并链接到相应指南。

`zig build test-all` 运行单元测试、编译诊断和真实 io_uring 集成测试。内核要求见[后端配置](docs/io_uring.zh-CN.md)。

## 许可证

[Mozilla Public License 2.0](LICENSE)
