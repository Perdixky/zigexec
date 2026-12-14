<p align="center">
  <a href="https://perdixky.github.io/zigexec/"><img src="website/assets/mark.svg" alt="Visit the zigexec website" width="180" height="162"></a>
</p>

# zigexec

[![Zig 0.17.1](https://img.shields.io/badge/Zig-0.17.1-e87a23?logo=zig&logoColor=white)](.zigversion)
[![MPL-2.0](https://img.shields.io/badge/license-MPL--2.0-78a629)](LICENSE)
[![Pages deployment](https://img.shields.io/github/actions/workflow/status/Perdixky/zigexec/pages.yml?branch=main&label=pages&logo=github)](https://github.com/Perdixky/zigexec/actions/workflows/pages.yml)
[![View documentation](https://img.shields.io/badge/view-documentation-007ec6)](https://perdixky.github.io/zigexec/docs/)
[![Latest release](https://img.shields.io/github/v/release/Perdixky/zigexec?color=7861cc)](https://github.com/Perdixky/zigexec/releases/latest)

**[Visit website ↗](https://perdixky.github.io/zigexec/)** · [API](https://perdixky.github.io/zigexec/docs/reference/)　 / 　**English** · [简体中文](README.zh-CN.md)

**Compose concurrent tasks and asynchronous I/O in Zig.** On Linux, the same sender/receiver API schedules work on a thread pool, sets deadlines, reads files and handles TCP, UDP and Unix sockets.

## Run the example

Use **Zig 0.17.1** on Linux. The first example uses only a thread pool, so you can leave TLS off.

```sh
git clone --depth 1 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build --fetch=all
zig build run -Dtls=false
```

The [example](examples/pipeline.zig) schedules three squares on a thread pool, waits for all three results and adds them up. It prints

```text
3² + 4² + 5² = 50
```

## When does the work start?

A sender describes work. In this small program, `double` runs only after `syncWait` starts the operation.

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

The program prints `42`. `try` propagates errors, `orelse` handles a stop and the first tuple field holds the value. See [project setup](docs/getting_started.md).

## Compose a data pipeline

In the development version after v0.2.0, write stages in execution order. Reuse `double` from above to transform each item before batching.

```zig
const first_five = ex.pipe.take(5).chunk(3);
const doubled = ex.pipe.take(5).through(double, .{}).chunk(3);
```

Like `then`, `through` takes a [function or struct type followed by captures](docs/combinators.md#functions-and-callback-structs). See the [pipeline walkthrough](docs/pipelines.md) and [migration guide](docs/migration.md).

## Find a guide

| Task | Start here |
|---|---|
| Run work in parallel or race a deadline | [Composition](docs/combinators.md) · [Timers and concurrency limits](docs/coordination.md) |
| Batch inputs or move messages through a bounded queue | [Data pipelines](docs/pipelines.md) · [Ownership and cancellation](docs/lifetimes.md) |
| Serve TCP connections or read a file | [Networking](docs/networking.md) · [Files and pipes](docs/files.md) |
| Look up a type or diagnose kernel errors | [API index](docs/reference.md) · [io_uring](docs/io_uring.md) |

**Upgrading from 0.1?** `ex.sender` still works. New code can use `ex.pipeline` and must move unique handles through `sendOwned(&item)`. See the [migration guide](docs/migration.md) and [buffer pool measurements](benchmarks/results/2026-12-12-owned-pipeline.md).

## Verify your setup

Run `zig build test -Dtls=false` for unit tests. The default TLS build needs OpenSSL development headers. The full `zig build test-all` suite also requires access to io_uring, Python 3 and the OpenSSL CLI.

[All documentation](docs/README.md) · [Mozilla Public License 2.0](LICENSE)
