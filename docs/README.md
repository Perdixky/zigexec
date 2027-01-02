# zigexec documentation

**English** · [简体中文](README.zh-CN.md) · [Repository](../README.md)

Start with [Getting started](getting_started.md) for a working program, or look up a name in the [API reference](reference.md). For changes in v0.4.0 and earlier releases, see the [migration guide](migration.md).

## Follow a value

1. [Compose senders](combinators.md) to transform a value, recover from errors and join concurrent tasks.
2. [Manage a group of tasks](scopes.md) with `letAsyncScope` and `spawn`.
3. [Trace ownership](lifetimes.md) from the first connection through final cleanup.

## Build an application

| Goal | Guide |
|---|---|
| Accept connections, select a framing format or reuse buffers | [Networking](networking.md) |
| Handle short reads, enumerate directories or copy bytes between descriptors | [Files, directories and pipes](files.md) |
| Race a deadline, limit sessions or put a bound on a queue | [Timers, channels and permits](coordination.md) |
| Size the rings, move work off the reactor or diagnose setup failures | [io_uring driver](io_uring.md) |

## Check the evidence

Read the [runnable examples](../examples/), inspect the [ownership tests](../tests/ownership.zig) or reproduce the [benchmarks](../benchmarks/README.md). The [queue comparison](../benchmarks/results/2026-12-12-owned-pipeline.md) reports payload size, concurrency, throughput and tail latency for each configuration.
