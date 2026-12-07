# Execution and ownership

**English** · [简体中文](lifetimes.zh-CN.md) · [Home](../README.md)

## Environment and cancellation

Use `syncWait(.{})` for work with no extra environment requirements. Pass `.{ .allocator = allocator }` for tasks that allocate through their environment. `readEnv()` and `readAllocator()` expose the environment to a pipeline. APIs such as `IoUring.init` and `split` take their own allocator, whose lifetime extends through release of those resources.

For cancellation, keep a `StopSource` at a stable address, pass its token in the environment or through `withStopToken`, and call `requestStop()`. Stop is cooperative. Keep data and operation storage alive until completion and cleanup. Deinitialize the source after stop callbacks and stop requests have finished.

Stop callbacks may run synchronously during registration or on the thread that requests stop. Removing a callback waits for an invocation on another thread. For custom receivers that cannot be cancelled, use `UnstoppableEnv` to omit stop callback storage.

## Stable operation storage

A custom sender declares `Values`, `Operation(R)`, and `connectInto(out, receiver)`. Its receiver provides `getEnv()`, `setValue(*const Values)`, `setError(anyerror)`, and `setStopped()`. Connection constructs the concrete operation at its final address and leaves execution to `start()`.

```zig
var operation: ex.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
ex.connectInto(&operation, sender, &receiver);
operation.start();
```

Keep the connected operation immovable from connection through cleanup. Completion may destroy its storage. Signal exactly one terminal result and make the callback the final access to the completed operation. Success values borrow storage from the operation. Copy values that have independent lifetimes, and take any I/O handoff slots before their owner is cleaned up.

When managing a connection directly, call `cleanupOperation(&operation, continuation)` after consuming the result and before releasing or reusing storage. Cleanup may be asynchronous. `syncWait` drives its caller-thread run loop through cleanup and copies the completion tuple. Copies of pointers and slices still refer to their original storage.

## Shared work and scopes

- `split(allocator)` starts one upstream operation when the first subscriber starts. Every subscriber sees its cached result. Keep a shared owner until each borrowed sender starts. Use `clone()` for a second owner and call `deinit()` once per owner. Any subscriber can request stop of the shared operation.
- The final reference triggers upstream cleanup. A successful subscription that carries an I/O handoff slot retains the shared state until the subscription is cleaned up. The handoff can be taken once across all subscriptions. `splitWithScheduler` supplies a start scheduler to the upstream. Keep that scheduler alive through upstream cleanup.
- `SimpleCountingScope` tracks associations and `CountingScope` adds cooperative stop. `close()` closes admission, `requestStop()` requests cancellation, and `join()` waits for associations to retire. Pending joins use the start scheduler in their environment, which `syncWait` provides when absent.
- `spawn(sender, scope.getToken(), env)` creates independently owned work. Supply an allocator and handle the child’s errors and values before spawning. `runInScope(scope, producer)` closes admission and joins when the producer ends. Producer failure or stop also requests cancellation of active children.
- `associate` acquires an explicit scope association for lazy work. Use `sender()` to borrow it or `takeSender()` to transfer it on start.

See [scope examples and tests](../tests/counting_scope.zig), [shared state tests](../tests/shared.zig), and the [public exports](../src/root.zig).
