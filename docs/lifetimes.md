# Execution and ownership

**English** · [简体中文](lifetimes.zh-CN.md) · [Documentation](README.md)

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
- `SimpleCountingScope` tracks associations and `CountingScope` adds cooperative stop (following P3149 + P3815). `close()` closes admission, `requestStop()` requests cancellation, and `join()` waits for associations to retire. Pending joins use the start scheduler in their environment, which `syncWait` provides when absent.
- `spawn(sender, scope.getToken(), env)` creates independently owned work. Supply an allocator and handle the child’s errors and values before spawning.
- `spawnFuture(sender, scope.getToken(), env)` eagerly launches work associated with a scope token and returns a directly composable value-owning one-shot sender delivering its result (supporting `move()` and `deinit()` to cancel and abandon unconsumed futures).
- `associate(sender, scope.getToken())` acquires an explicit scope association and returns a directly composable value-owning one-shot sender (supporting `move()`, `clone()`, `isEngaged()`, and `deinit()` for unconnected paths). Custom scope tokens and associations are checked at compile time via `meta.isScopeToken` and `meta.isScopeAssociation`.

See [scope examples and tests](../tests/counting_scope.zig), [shared state tests](../tests/shared.zig), and the [public exports](../src/root.zig).

## I/O handoffs

Prefer resource-owning senders (`fs.open`, `fs.openDir`, `pipe.open`, `pc.listen`, `pc.initiate`, `listener.accept`, `sync.channel`). They deliver borrowed views marked `borrowed_result` on the value channel and close asynchronously at `.retire()` or outer cleanup; `syncWait` and `retire` reject escaping views at compile time. Independently acquired tickets can still be handed downstream.

Explicit acquisition senders such as `fs.openFile` transfer ownership through a one-shot ticket. Take it from a continuation. `syncWait` checks at compile time that its result has no outstanding I/O tickets. In this example the owner survives the call to `syncWait`.

```zig
const C = *ex.IoUring;
const File = ex.fs.File(C);
const Open = ex.fs.OpenFile(C);
const Take = struct {
    owner: *File,
    pub fn call(self: @This(), ticket: ex.meta.ValueOf(Open)) !void {
        try ticket.take(self.owner);
    }
};

var owner: File = .{};
const open = ex.fs.openFile(ctx, ex.fs.cwd, "/dev/null", .{});
_ = (try open.then(Take, .{&owner}).syncWait(.{})) orelse return;
const close: File.Close = owner.close();
_ = try close.syncWait(.{});
```

`owner.view()` borrows a live handle. `owner.close()` returns a sender that closes admission, asks in-flight borrowers to stop, and waits for them to retire before closing the descriptor. Wait for that sender before reusing the owner storage. To give the fd back to raw-fd code, call `owner.release()` after outstanding borrows have retired.

## Choose a lifetime boundary

| Situation | Lifetime boundary |
|---|---|
| Wait for a single ordinary result | `syncWait` |
| Read chunk bytes or a directory entry | Completion and cleanup of the item handler |
| Return an already owned fd to regular code | Take the acquisition ticket in a continuation |
| Start independent children during production | An explicit counting scope and a join |
| Free storage used by custom work | Terminal completion followed by operation cleanup |

The [lifetime tests](../tests/lifetime.zig) cover borrowed values across scheduler hops. The [async I/O tests](../tests/async_io.zig) demonstrate shared tickets, nested file acquisition, and asynchronous cleanup using the wait loop.

## Implement a sender

This sender computes its result at start. The tuple lives in the operation and the receiver call is the operation's final access.

```zig
const Number = struct {
    value: i64,
    pub const Values = ex.Values(.{i64});
    pub const can_error = false;

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.TypedReceiver(Values, R),
            result: Values,

            pub fn start(self: *@This()) void {
                self.receiver.setValue(&self.result);
            }
        };
    }

    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver), .result = .{self.value} };
    }
};

const result = (try ex.asSender(Number{ .value = 7 }).syncWait(.{})).?;
```

For deferred I/O, register cancellation before submitting the request and unregister before publishing the terminal result. If the sender holds resources beyond completion, implement `cleanup(self, continuation)` and call `continuation.run()` once teardown is done. See [the I/O sender](../src/io/sender.zig) and [the cleanup helper](../src/execution/cleanup.zig).
