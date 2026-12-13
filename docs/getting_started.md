# Getting started

**English** · [简体中文](getting_started.zh-CN.md) · [Documentation](README.md)

Run the parallel example, then add zigexec to your own application. This guide uses Linux, Zig 0.17.1 and the development version of zigexec. If you use v0.2.0, check the [migration guide](migration.md) before trying the new pipe methods.

## Build this checkout

Leave TLS off for the first run. This example uses a thread pool and does not need an io_uring context.

```sh
git clone --depth 1 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build --fetch=all
zig build run -Dtls=false
```

The build script imports `translate_c` during configuration, even with TLS disabled. Fetch all dependencies once per project to avoid a missing module error.

Expect `3² + 4² + 5² = 50`. Open [pipeline.zig](../examples/pipeline.zig) and follow three calls.

1. `startsOn(cpu)` sends each square to the thread pool.
2. `whenAll` waits for the branches and passes the results to `Sum` in argument order.
3. `syncWait` starts the entire chain and returns the result after cleanup.

## Add zigexec to a Zig project

Place your app and `zigexec` in the same parent directory. Add this entry to `.dependencies` in the app’s `build.zig.zon`.

```zig
.zigexec = .{ .path = "../zigexec" },
```

In the app’s `build.zig`, import the module after creating `exe`. Reuse the executable’s target and optimization mode.

```zig
const dep = b.dependency("zigexec", .{
    .target = target,
    .optimize = optimize,
    .tls = false,
});
exe.root_module.addImport("zigexec", dep.module("zigexec"));
```

For TLS, remove `.tls = false` and install OpenSSL development headers. The build uses `ziglang/translate-c` to generate bindings.

## Run a sender

Use this program as the application entry point. Run `zig build --fetch=all` once in the app directory, then `zig build run` and expect `42`.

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

`just(21)` supplies an `i64` and `then` passes it to `double`. Only a successful operation reaches the print statement.

| Completion | What the program does |
|---|---|
| Value | `result[0]` reads the first field of the success tuple. |
| Error | `try` propagates the error to the caller. |
| Stopped | `syncWait` returns `null` and `orelse return` exits early. |

## Run the I/O examples

Return to the zigexec checkout and check that the system allows [io_uring](io_uring.md).

| Command | What to expect |
|---|---|
| `zig build run-io -Dtls=false` | `read 14 bytes: hello io_uring` |
| `zig build run-async-echo -Dtls=false -- 9000` | Echo bytes on `127.0.0.1:9000`. |
| `zig build run-async-echo -Dtls=false -- 9000 --pooled` | Queue messages in reusable buffers. |
| `zig build run-async-echo -Dtls=false -- 9000 --multishot` | Receive with io_uring provided buffers. |

Run one echo mode at a time. In another terminal, run `nc 127.0.0.1 9000`, type a line and check the reply. Press Ctrl+C in the server terminal to exit.

## Choose a test suite

- `zig build test -Dtls=false` runs the unit tests.
- `zig build test-all` includes compile-time diagnostics, kernel I/O and TLS tests. Install Python 3, the OpenSSL CLI and development headers.
- `zig build test-echo test-echo-multishot` checks loopback services and buffer exhaustion.

Continue with [sender composition](combinators.md) or [build a TCP service](networking.md).
