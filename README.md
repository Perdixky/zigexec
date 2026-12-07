# zigexec

**English** · [简体中文](README.zh-CN.md)

Composable sender/receiver execution and async I/O for Zig on Linux. Use the same pipeline API for thread-pool work, timers, files, and TCP, UDP, or Unix sockets.

## Quick start

Use Zig 0.17.1, the version verified by this repository.

```sh
zig build run                     # Run the parallel pipeline example
zig build test                    # Run unit tests
zig build run-async-echo -- 9000    # Listen on 127.0.0.1:9000
```

A sender describes work. It starts when a consumer such as `syncWait` runs it.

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

To use a local checkout from another project, add `.zigexec = .{ .path = "../zigexec" }` to its `.dependencies` in `build.zig.zon`. Then add the module to your executable in `build.zig`.

```zig
const dep = b.dependency("zigexec", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigexec", dep.module("zigexec"));
```

## Guides

| Topic | What it covers |
|---|---|
| [Sender composition](docs/combinators.md) | Callbacks, scheduling, joins, and repetition |
| [Execution and ownership](docs/lifetimes.md) | Cancellation, allocators, shared results, scopes, and custom senders |
| [Async I/O](docs/io_uring.md) | Scoped sockets and files, byte streams, timers, and io_uring setup |
| [Benchmarks](benchmarks/README.md) | Recent measurements, reproduction commands, and the results archive |

Run `zig build test-all` for unit tests, compile-time diagnostics, and real io_uring integration tests. The integration tests require a kernel and environment that permit io_uring.

## License

[Mozilla Public License 2.0](LICENSE)
