# zigexec

[English](README.md) · **简体中文**

面向 Linux 的 Zig sender/receiver 执行库和异步 I/O 库。线程池任务、定时器、文件以及 TCP、UDP 和 Unix 套接字使用同一套组合接口。

## 快速开始

使用仓库已验证的 Zig 0.17.1。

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

## 使用指南

| 主题 | 内容 |
|---|---|
| [Sender 组合](docs/combinators.zh-CN.md) | 回调、调度、并发汇合和重复执行 |
| [执行与所有权](docs/lifetimes.zh-CN.md) | 取消、分配器、共享结果、作用域及自定义 sender |
| [异步 I/O](docs/io_uring.zh-CN.md) | 套接字和文件的作用域管理、字节流、定时器及 io_uring 配置 |
| [性能基准](benchmarks/README.md) | 近期测量、复现方式和历史结果 |

`zig build test-all` 运行单元测试、编译诊断测试与真实 io_uring 集成测试。集成测试需要内核支持并允许进程使用 io_uring。

## 许可证

[Mozilla Public License 2.0](LICENSE)
