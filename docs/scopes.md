# Async scopes and senders

**English** · [简体中文](scopes.zh-CN.md) · [Documentation](README.md)

Use `whenAll` for a fixed set of branches. Use `letAsyncScope` when new work appears at run time. Each call to `spawn` starts one operation. Only the accept loop repeats in this example.

```zig
// Simplified from AcceptLoop.call in examples/async_echo.zig.
return ex.sequence(.{
    permits.acquireOwnedPermit(),
    listener.acceptOwned(),
})
    .then(Spawn, spawn)
    .uponError(printTransientAcceptError, .{})
    .repeatUntil();
```

The outer `syncWait` drives [io_uring](io_uring.md#drive-the-event-loop) on the thread that created the context. The scope shares that loop and waits for its children to retire.

In [async_echo.zig](../examples/async_echo.zig), `pc.listen(...).letValue(Serve, ...)` owns the listener through the last session. `Spawn.call` receives an owned permit and pending socket, starts the session and returns whether to stop accepting.

```zig
var session = permit.move().hold()
    .letValue(pending.move().open().letValue(Session, .{ .args = self.echo_args }), .{})
    .uponError(printError, .{});
errdefer ex.execution.cleanup.discardSender(&session);
try self.sessions.spawn(session);
```

```sh
zig build run-async-echo -Dtls=false -- 9000 --max-connections 128
```

[P3149R11 §4.4](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3149r11.html) shows a listener loop that spawns one task per connection. In our example the scope waits for sessions and `sync.Semaphore` limits simultaneous connections. Direct echo reads and writes in sequence. Only `--queued` and `--pooled` create a [bounded channel](coordination.md) between the reader and writer of each connection.

A permit is returned after socket cleanup. On admission failure the caller discards the unstarted session with `errdefer`. Direct echo retains the lease until send cleanup. Queued sessions transfer each owned frame directly to the channel. Use `--sessions N` to stop accepting after N admissions and wait for the sessions.

## Lifetime and errors

- `letAsyncScope` calls its callback with `ex.AsyncScopeToken` followed by the scoped listener view. The callback returns `void`, a sender, or an error union of either. The body retires before join, so an association held by that operation cannot block itself. Borrowed body results are rejected.
- `token.spawn(work)` inherits the allocator and start scheduler. The token attaches scope cancellation. Jobs have empty success tuples. A child error records the first error and asks siblings to stop. Handle session-local errors before spawning to keep unrelated sessions alive. Factory failure, body failure and body cancellation also request stop. A successful body leaves outstanding children free to finish or spawn additional work.
- `token.spawnFuture(work)` starts work immediately and returns a one-shot observer. Observe or abandon it inside the scope. If the observer is canceled it can finish with stopped while work continues. The scope retains the worker until cleanup. A result already available wins. A ready, unconsumed future still holds an association.
- Explicit `SimpleCountingScope` and `CountingScope` retain the low-level API. `associate` registers immediately and starts lazily. `close` closes admission. `requestStop` on `CountingScope` requests cancellation independently. Start `join()` and wait before destruction. Explicit `ex.spawn` requires handled errors and an allocator. Rejected handoffs return `error.ScopeClosed`. A rejected `spawnFuture` consumes its input and returns a stopped observer.

## Execution policies

```zig
const policy = ex.parallel(pool.getScheduler(), 4);
const work = ex.just(&output)
    .bulkChunked(policy, output.len, computeRange, .{})
    .bulkUnchunked(policy, output.len, normalize, .{});
```

`computeRange(begin, end, &output)` receives disjoint half-open ranges. `normalize(index, &output)` visits each index once on success. Each lane has its own callback copy. Synchronize access to shared captures. The lane count fixes the size of the operation at compile time. The implementation schedules one sender per lane. A single lane runs directly. Multiple lanes use `whenAll` for completion and cancellation. `ex.sequenced` runs one inline lane. The original `bulk(count, f, args)` still runs on the completion thread.

## How the proposals map to Zig

| Specification | Behavior and limits |
|---|---|
| [P2300R10](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2024/p2300r10.html) · [adaptors](https://eel.is/c++draft/exec.adapt) | `connectInto` fixes the operation address. One `Values` tuple per sender. `intoVariant` groups it into `.value`. `whenAllWithVariant` preserves each tuple. `stoppedAsOptional` takes a single value. `stoppedAsError` maps stopped to a supplied Zig error. |
| [P3149R11](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3149r11.html) · [P3815R1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3815r1.html) · [LWG 4504](https://cplusplus.github.io/LWG/issue4504) | The token registers. The association owns the registration through `take` and `deinit`. An idle join completes inline, including after previous work. |
| [P3914R0](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3914r0.html) · [P3923R0](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3923r0.html) · [LWG 4540](https://cplusplus.github.io/LWG/issue4540) · [4568](https://cplusplus.github.io/LWG/issue4568) | A future has its own stop state. The allocator releases the node before the association is released. Observation and cancellation arbitrate under one lock. Zig fixes `Values` statically, so the empty-environment C++ signature correction has no direct equivalent. |
| [P3296R6](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2026/p3296r6.html) | `letAsyncScope` is a proposal-based extension. Zig uses the first `anyerror`. It has no C++ exception conversion or variadic error type list. |
| [P3284R4](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3284r4.html) · [on](https://eel.is/c++draft/exec.on) · [affine](https://eel.is/c++draft/exec.affine) · [P4453R1](https://www9.open-std.org/JTC1/SC22/WG21/docs/papers/2026/p4453r1.html) | `writeEnv` overlays supplied fields. `unstoppable` replaces the child stop token. `on(scheduler, sender)` restores the start scheduler. `onWith` returns a subchain to the upstream success scheduler. `affine` shields only the return hop and elides it for guaranteed inline completions. `getSchedulerAllocator` falls back to `getAllocator`. |
| [P3481R5](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3481r5.html) · [P3826R5](https://open-std.org/JTC1/SC22/WG21/docs/papers/2026/p3826r5.html) · [when_all](https://eel.is/c++draft/exec.when.all) | Explicit Zig scheduler policies and static callback specialization. `whenAll` forwards stop requests and waits for children. No global replaceable parallel backend, coroutine task runtime or general C++ domain transformation system. |

`split`, `whenAny`, `repeatUntil` and `finishWith` remain Zig extensions. See [scope and sender tests](../tests/structured.zig) and [future tests](../tests/spawn_future.zig).

See the [paper-by-paper review in Chinese](wg21.zh-CN.md) for design decisions, tests and remaining gaps.
