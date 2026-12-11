# zigexec documentation

**English** · [简体中文](README.zh-CN.md) · [Repository](../README.md)

## Start here

- [Getting started](getting_started.md) — build the examples, add zigexec to another Zig project, and run your first sender.
- [Compose senders](combinators.md) — pass values between stages, recover from errors, join tasks, and choose a scheduler.

## Build with asynchronous I/O

- [TCP, UDP, and Unix sockets](networking.md) — run a bounded echo service, handle streams and datagrams, and resolve hostnames.
- [Data pipelines](pipelines.md) — compose sources, synchronous transforms, and asynchronous sinks.
- [Files, directories, and pipes](files.md) — open a file in a scope, transfer bytes, enumerate a directory, or copy from one fd to another.
- [Timers, channels, and permits](coordination.md) — race an operation against a deadline, consume periodic ticks, and apply backpressure.

## Reference and internals

- [Execution and ownership](lifetimes.md) — cancellation, shared senders, scope lifetime, and the custom sender protocol.
- [io_uring backend](io_uring.md) — queue sizing, reactor scheduling, cancellation, and integration tests.
- [API index](reference.md) — find a public entry point by namespace, with result and error details.
- [Benchmarks](../benchmarks/README.md) — measurements and instructions for reproducing them.
