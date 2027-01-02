<p align="center">
  <a href="https://perdixky.github.io/zigexec/"><img src="website/assets/mark.svg" alt="Visit the zigexec website" width="180" height="162"></a>
</p>

# zigexec

[![Zig 0.18 dev](https://img.shields.io/badge/Zig-0.18%20dev-e87a23?logo=zig&logoColor=white)](.zigversion)
[![MPL-2.0](https://img.shields.io/badge/license-MPL--2.0-78a629)](LICENSE)
[![Pages deployment](https://img.shields.io/github/actions/workflow/status/Perdixky/zigexec/pages.yml?branch=main&label=pages&logo=github)](https://github.com/Perdixky/zigexec/actions/workflows/pages.yml)
[![View documentation](https://img.shields.io/badge/view-documentation-007ec6)](https://perdixky.github.io/zigexec/docs/)
[![Latest release](https://img.shields.io/github/v/release/Perdixky/zigexec?color=7861cc)](https://github.com/Perdixky/zigexec/releases/latest)

**[Visit website ↗](https://perdixky.github.io/zigexec/)** · [API](https://perdixky.github.io/zigexec/docs/reference/) · [简体中文](README.zh-CN.md)

**Compose concurrent tasks and asynchronous I/O in Zig.** The sender/receiver core works independently of Linux I/O. On Linux, zigexec also provides timers, file operations and TCP, UDP and Unix sockets. Use [`-Dcore=true`](docs/getting_started.md#use-the-execution-core-on-its-own) to build just the core.

## Run the example

Use **Zig 0.18.0-dev.2015+515fccac4** on Linux. The first example uses only a thread pool, so you can leave TLS off.

```sh
git clone --depth 1 --branch v0.4.0 https://github.com/Perdixky/zigexec.git
cd zigexec
zig build run -Dtls=false
```

The [example](examples/when_all.zig) schedules three squares on a thread pool, waits for all three results and adds them up. It prints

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

## Run a group of related tasks

The [echo server](examples/async_echo.zig) accepts one connection per iteration. The semaphore limits live connections. Each session runs independently, and the listener stays alive until the last session retires.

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

## Find a guide

| Task | Start here |
|---|---|
| Run work in parallel or race a deadline | [Composition](docs/combinators.md) · [Timers and concurrency limits](docs/coordination.md) |
| Launch tasks dynamically or bound a queue | [Scopes](docs/scopes.md) · [Channels](docs/coordination.md) |
| Serve TCP connections or read a file | [Networking](docs/networking.md) · [Files and pipes](docs/files.md) |
| Look up a type or diagnose kernel errors | [API index](docs/reference.md) · [io_uring](docs/io_uring.md) |

**Upgrading from 0.3?** See the [migration guide](docs/migration.md) for changes to the io_uring event loop, custom senders and operation cleanup.

## Verify your setup

Run `zig build test -Dtls=false` for unit tests. The default TLS build needs OpenSSL development headers. The full `zig build test-all` suite also requires access to io_uring, Python 3 and the OpenSSL CLI.

[All documentation](docs/README.md) · [Mozilla Public License 2.0](LICENSE)
