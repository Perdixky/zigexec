# zigexec

**English** · [简体中文](README.zh-CN.md)

Composable sender/receiver execution and async I/O for Zig on Linux. Use the same pipeline API for thread-pool work, timers, files, and TCP, UDP, or Unix sockets.

## Quick start

Use Zig 0.17.1, the version verified by this repository.

TLS builds use OpenSSL development headers and the Zig 0.17 branch of `ziglang/translate-c`. Use `-Dtls=false` for a plaintext-only build. `zig build test-tls` also needs the OpenSSL CLI and Python 3.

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

## Documentation

Browse the [documentation index](docs/README.md) for tutorials and reference pages.

- [Getting started](docs/getting_started.md) covers integration into a Zig build and running the examples.
- [Networking](docs/networking.md) walks through a TCP echo service, sockets, and DNS.
- [API index](docs/reference.md) lists entry points by namespace and links to their guides.

`zig build test-all` runs unit tests, compile-time diagnostics, and real io_uring integration tests. See [backend setup](docs/io_uring.md) for the kernel requirements.

## License

[Mozilla Public License 2.0](LICENSE)
