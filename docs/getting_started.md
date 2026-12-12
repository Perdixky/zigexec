# Getting started

**English** · [简体中文](getting_started.zh-CN.md) · [Documentation](README.md)

## Build this checkout

The examples in this guide were verified on Linux with Zig 0.17.1. Internal blocking synchronization uses Zig’s standard library. File and network examples also require io_uring to be permitted.

TLS builds use OpenSSL development headers and the Zig 0.17 branch of `ziglang/translate-c`. Use `-Dtls=false` for a plaintext-only build. `zig build test-tls` also needs the OpenSSL CLI and Python 3.

```sh
git clone --branch v0.2.0 --depth 1 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build run
```

The parallel example prints `3² + 4² + 5² = 50`. Run `zig build test` for the unit tests and `zig build test-all` to include compile-time diagnostics and kernel I/O tests. Use [io_uring setup](io_uring.md) to diagnose kernel or sandbox failures.

## Add zigexec to a Zig project

With the app and zigexec checked out side by side, add this entry to the app's `.dependencies` in `build.zig.zon`.

```zig
.zigexec = .{ .path = "../zigexec" },
```

In the app's `build.zig`, pass the same target and optimization mode you use for the executable.

```zig
const dep = b.dependency("zigexec", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigexec", dep.module("zigexec"));
```

## Run a sender

Use the following as the app's entry point. It prints `42`.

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

`just(21)` supplies an `i64`. `then(Double, .{})` consumes it and stores the result for the next stage. `syncWait` starts the pipeline and waits through cleanup. `try` handles the error channel and `orelse` handles stopped. On success, the tuple's first field contains the result.

## Run the I/O examples

| Command | What you can observe |
|---|---|
| `zig build run-io` | Write to an anonymous file and read back exactly the number of bytes written. |
| `zig build run-async-echo -- 9000` | Echo TCP bytes over loopback using scoped connections. |
| `zig build run-async-echo -- 9000 --multishot` | Run the same service with provided receive buffers. |

To use the echo server from another terminal, run `nc 127.0.0.1 9000` and type a line. Press Ctrl+C in the server terminal to exit the example. For cooperative shutdown inside an application, see [service cancellation](networking.md#configure-and-serve).

Next, [compose senders](combinators.md) or follow the [networking guide](networking.md).
