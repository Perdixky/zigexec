# Execution and ownership

**English** · [简体中文](lifetimes.zh-CN.md) · [Documentation](README.md)

Keep three lifetimes separate. A sender describes **what to run**, a connected operation owns **execution state**, and a successful receiver may own **the result**. A request to stop does not end any of these lifetimes by itself.

## Environment and cancellation

Use `syncWait(.{})` for work with no extra environment requirements. Pass `.{ .allocator = allocator }` for tasks that allocate through their environment. `readEnv()` and `readAllocator()` expose the environment to a pipeline. APIs such as `IoUring.init` and `split` take their own allocator, whose lifetime extends through release of those resources.

`syncWait(.{})` supplies a `RunLoop.Scheduler` driven by the calling thread. Pass `.{ .start_scheduler = scheduler }` to supply a concrete handle directly. Custom receivers can return `ex.protocol.environment.Environment(Token, Scheduler)`. Use `ex.protocol.environment.StartSchedulerOf(ex.protocol.receiver.EnvOf(R))` to query the handle type. Replacing the stop token preserves that type. The fixed runtime forms remain available through `ex.protocol.environment.Env`, `ex.protocol.environment.UnstoppableEnv` and `ex.StartScheduler.init(...)`. The `ex.protocol.environment.Env` snapshot returned by `readEnv()` still borrows the underlying scheduler resources.

A return hop submits to the captured scheduler. An explicit `InlineScheduler` runs the task on the thread submitting the hop. A closed scheduler also reports rejection there. A handle type alone cannot establish the original thread or execution context.

For cancellation, keep a `StopSource` at a stable address, pass its token in the environment or through `withStopToken`, and call `requestStop()`. Stop is cooperative. Keep data and operation storage alive until completion and cleanup. Deinitialize the source after stop callbacks and stop requests have finished.

Stop callbacks may run synchronously during registration or on the thread that requests stop. Removing a callback waits for an invocation on another thread. For custom receivers that cannot be cancelled, use `UnstoppableEnv` to omit stop callback storage.

## Stable operation storage

A custom sender declares `Values`, `Operation(R)` and `connectInto(out, receiver)`. `ex.protocol.sender.isSender(S)` checks declarations and signatures. Once the receiver is known, `ex.protocol.operation.OperationOf(S, R)` checks the concrete operation. The receiver supplies `getEnv()` and `setValue(self, result: Errors!Values) void`. Both success and failure go through `setValue`. Only paths that deliver a stopped completion require `setStopped(self) void`.

```zig
const Receiver = struct {
    const Values = ex.Values(.{i32});
    outcome: ?(error{Invalid}!i32) = null,

    pub fn getEnv(_: *@This()) ex.protocol.environment.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(self: *@This(), result: error{Invalid}!Values) void {
        const values = result catch |err| {
            self.outcome = err;
            return;
        };
        self.outcome = values[0];
    }
    pub fn setStopped(self: *@This()) void {
        self.outcome = null;
    }
};
```

Use `ex.execution.receiver.Receiver(Values, R)` in the operation. Call `self.receiver.setValue(.{value})` for success or `self.receiver.setValue(error.Invalid)` for failure. Forward an existing `Errors!Values` with `self.receiver.setValue(result)`. A generic receiver can take `result: anytype` to preserve the exact error set.

Manual connection consumes a mutable sender. Connect at the final address, then start the operation.

```zig
var sender = ex.just(@as(i32, 42));
var receiver = Receiver{};
var operation: ex.execution.connect.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
ex.execution.connect.connectInto(&operation, &sender, &receiver);
operation.start();
ex.execution.cleanup.cleanupOperation(&operation);
```

`ex.execution.connect.connectInto` rejects a sender passed by value or through `*const S`. The operation takes ownership at connection time. Calling `sender.connectInto(&child, receiver)` on the fluent facade also consumes the sender. Custom implementations still declare `pub fn connectInto(self: Self, out: anytype, receiver: anytype) void`. They receive an already owned `self`.

- If the sender implements `pub fn move(self: *Self) Self`, connection calls it once. To support `defer sender.deinit()`, leave the original variable empty and safe to destroy, as `associate` and `spawnFuture` do.
- Without a hook, the framework takes the value and sets the source to `undefined`. Reinitialize it before reading, reconnecting or destroying it. Zig cannot enforce this or invalidate earlier copies. For a second connection construct another sender or call `clone()` before the move if supported.
- By-value APIs such as `then`, `syncWait` and `spawn` still accept temporaries. They cannot clear the caller's variable. Use `sender.move().syncWait(.{})` to transfer a named resource owner explicitly. For a call such as `spawn` that can fail before connection, keep the caller's error cleanup armed until ownership transfers on success.

A successful delivery transfers the tuple by value. Pass a newly created value directly. If the operation's `deinit()` releases a handle in `self.pending`, clear the field before delivery. Passing a value leaves its source field unchanged.

```zig
const handle = self.pending.?;
self.pending = null;
self.receiver.setValue(.{handle});
```

For resources already stored in a tuple, use `self.receiver.setValue(ex.execution.ownership.moveValue(&self.output))`. A custom `move()` should leave the original handle safe to clean up. In the absence of a hook, cleanup must skip any fields left `undefined` by the move. See the [ownership tests](../tests/ownership.zig).

Connect at the final address. Signal exactly once per start. After calling `setValue` or `setStopped`, the producer’s `start()`, deferred statements and callbacks for that round must no longer access `self`. The receiver may finish cleanup and destroy the operation before `start()` returns. If another thread can complete immediately, save any independent data you still need in locals before publishing the work. The owner can still run `reset()` or `deinit()` according to the protocol. Lifecycle hooks can query the original receiver’s environment.

For large data, obtain the allocator with `try self.receiver.getEnv().getAllocator()` in a fallible helper and allocate the bytes on the heap. Pass a small handle containing the slice, allocator and a `deinit` method. A bare slice borrows its backing storage. The framework never chooses heap storage based on tuple size. See the [buffer handoff tests](../tests/lifetime.zig).

In debug and safe builds, `std.safety.Pinned` checks the connection address and `std.safety.ConfigurableState` checks lifecycle ordering. Each `Connection` can start at most once. Only unstarted or completed connections can enter cleanup. Adaptors use `ex.protocol.operation.ChildOf(S, R)` and `ex.execution.receiver.connectChild` to check each child independently. Checks diagnose premature or duplicate completion, reset or cleanup while pending, starting after cleanup and calls to `getEnv()` from a completed execution path. A loop can start a reusable child again after completion.

The [io_uring driver](io_uring.md) also checks addresses in debug and safe builds. Keep the pointer returned by `IoUring.init` and pass it around without copying the context itself. A raw `IoUring.Request` must stay in place from the first `submit` or `cancel` through handoff to its completion callback. Keep a `ProvidedBufferPool` in place from the first `preferReceivePool` or `RecvLoop.run` call until `deinit`. The same rule applies to an `io.Worker` from the first `job` or `detachedJob` call.

These checks require live storage. They cannot intercept direct field accesses, follow arbitrary pointers or replace thread synchronization. Callers driving raw implementations must enforce the ordering themselves. Safety builds also diagnose access through consumed buffer handles and results pointing into retiring operation storage. Run `zig build test-safety` to exercise the diagnostics.

After consuming the result, call `ex.execution.cleanup.cleanupOperation(&operation)` once. It returns `void` for an absent or synchronous hook. If `ex.execution.cleanup.DeinitResult(@TypeOf(operation)) != void`, the result is a lazy sender. Compose it into your pipeline or run `_ = try ex.execution.cleanup.cleanupOperation(&operation).syncWait(.{});` at a blocking boundary. When the connection has a cleanup hook, you can also call `operation.deinit()` directly. Keep the connection and original receiver alive at stable addresses through cleanup. The ordinary `syncWait` consumer takes the result and drives its own run loop through cleanup. Pointers and slices still refer to their original storage.

Call `ex.execution.cleanup.discardSender(&sender)` once to abandon an unconnected sender. After `connectInto`, the operation owns all resources, even if it never starts. The final receiver may immediately destroy the operation.

Use `ex.execution.cleanup.cleanupOperations(.{ &a, &b })` to clean up operations in order. When all steps are synchronous, it finishes immediately and returns `void`. If any step returns a sender, the entire sequence runs lazily. The cleanup sender's operation owns the intermediate state. The following example assumes at least one step returns a sender.

```zig
const cleanup = ex.execution.cleanup.cleanupOperations(.{ &a, &b });
_ = try cleanup.syncWait(.{});
```

## Unique success values

`ex.protocol.ownership.containsOwned(T)` checks for unique handles inside tuples, structs, arrays, optionals, error unions and unions. It detects ordinary result types with `move(*T) T` or `deinit(*T) void` automatically. Handles that allow channel transfer also declare `pub const channel_owned = true;`. A pointer borrows its target. Use tagged unions so cleanup can select the active field.

- Passing a handle to `just` transfers it to a one-shot sender. Use `ex.justMove(&handle)` to clear the old owner. An unstarted operation or discarded sender releases it.
- On success the receiver takes ownership of the entire tuple, including its handles. A consuming callback such as `then` or a `letValue` factory must forward or release each handle, including on error. A `bulk` callback only borrows the values for each iteration. The final receiver gets them on success.
- If `whenAll` fails or stops, it releases successful siblings' handles. `whenAny` and deadlines release losing handles and release the winner if cancellation suppresses delivery. `split` rejects unique results. Consume them before sharing or use a one-shot ticket.
- Passing a sender to `spawnFuture` transfers ownership on success. A closed scope returns a stopped future and discards the input. A returned error leaves the sender with the caller. Abandoning the future also releases an undelivered result.

See the [ownership tests](../tests/ownership.zig) for examples.

## Custom struct methods

| Method | Implemented by | Contract |
|---|---|---|
| `call(self, ...)` | Stateful callback | A combinator invokes it with bound arguments and upstream values. A plain function also works. |
| `reset(self: *Self)` | Reusable operation | Prepare the operation and its reusable children for another round. Return `void` or an empty sender. |
| `deinit(self: *Self)` | Connected operation | Release remaining resources once. Return `void` or an empty sender. |
| `deinit(self: *Self) void` | Unconnected sender or owned value | Release remaining resources synchronously. |
| `move(self: *Self) Self` | Sender or owned value | Optional. Transfer ownership to the returned value. |

An explicit `ex.execution.ownership.moveValue(&slot)` calls `move()` when supplied. Otherwise a raw move leaves the source slot `undefined` or clears an optional to `null`. Never run `deinit()` on uninitialized storage. `ex.justMove(&value)` transfers a value or nested tuple into a one-shot sender.

Forwarding `result` by value does not invoke a move hook. To discard an owned success in a receiver, bind it to a mutable local and call `ex.execution.ownership.discardOwned(&values)`.

### Lifecycle senders

Both operation hooks take only `*Self`. Return `void` for inline work or a sender with `Values = ex.Values(.{})`. The framework connects and starts it, then waits for its own cleanup before continuing. It forwards the receiver's allocator and scheduler and replaces its stop token with `NeverStopToken`. Handle errors inside the sender with `uponError` or `letError`. A fallible delivery fails compilation. An explicit stopped completion panics, so recover it inside the sender if necessary.

For example, an operation that holds a buffer until a trampoline task runs can return the task directly.

```zig
pub fn deinit(self: *Op) ex.TrampolineScheduler.Schedule.Then(release, .{*Op}) {
    return (ex.TrampolineScheduler{}).schedule().then(release, .{self});
}

fn release(self: *Op) void {
    self.buffer.release();
}
```

Omit either hook when there is no work to do. Generic operations can conditionally expose a hook with `pub const deinit = if (owns_value) release else null;`. The same pattern works for `reset`. In that case `@hasDecl` only checks for the name. Use `ex.protocol.operation.hasReset(Op)` and `ex.protocol.operation.hasDeinit(Op)` to check for actual work. The connection tracks its own start and completion independently of the reset hooks on reusable children.

`ex.execution.cleanup.ResetResult(Op)` and `ex.execution.cleanup.DeinitResult(Op)` give the return types of the helpers. An absent or synchronous hook yields `void`. Other hooks yield a sender. A sender may complete inline. In `repeat`, reset and final cleanup share a union. Synchronous hooks require no sender storage.

### Composing child operations

The parent's hooks choose which children to visit and in what order. For a single connected operation of type `Child`, return `ex.execution.cleanup.resetOperation(&self.child)` or `ex.execution.cleanup.cleanupOperation(&self.child)`. Their return types are `ex.execution.cleanup.ResetResult(Child)` and `ex.execution.cleanup.DeinitResult(Child)`.

A parent can reset children in forward order and release them in reverse order.

```zig
const Parts = @Tuple(&.{ *Child, *Child });

pub fn reset(self: *Op) ex.execution.cleanup.ResetAllResult(Parts) {
    return ex.execution.cleanup.resetOperations(.{ &self.first, &self.second });
}

pub fn deinit(self: *Op) ex.execution.cleanup.DeinitAllResult(Parts) {
    return ex.execution.cleanup.cleanupOperations(.{ &self.second, &self.first });
}
```

You can also pass a pointer to the entire tuple. For a tuple of type `Children`, `ex.execution.cleanup.cleanupOperations(&self.children)` returns `ex.execution.cleanup.DeinitAllResult(*Children)`. If any step returns a sender, the entire sequence starts lazily. Each hook sender and its own cleanup finish before the next step begins. For a union, visit only the active member.

Pass standalone nodes directly to `ex.execution.cleanup.cleanupOperation`. Their hooks receive an empty `UnstoppableEnv`. See the [lifecycle tests](../tests/lifecycle_senders.zig) and [scoped resource](../src/io/resource/scoped.zig).

### Reusing an operation in repeat

`repeat()` and `repeatUntil()` connect once by default. **Reset and final cleanup are independent.** The framework checks the type returned by `Operation(R)` at compile time.

| Operation hooks | Next round | End of connection |
|---|---|---|
| Neither | Call `start()` directly | No local cleanup |
| Only `reset()` | Call `reset()`, then `start()` | No local cleanup |
| Only `deinit()` | Call `start()` directly | Call `deinit()` once |
| Both | Call `reset()`, then `start()` | Call `deinit()` once |

Reset can rewind a cursor or release per-round resources. When it returns a sender, the loop waits for that sender and its cleanup, then checks cancellation again. Leave starting the next round and signaling the outer receiver to the loop.

Each `start()` ends with exactly one call to `setValue(result)` or `setStopped()`. Retire any callbacks that can access the round’s storage before signaling, and make the signal your last access to `self`. The loop owns the operation. It consumes the result, waits for the child’s `start()` to return, and checks for stop before preparing another round. It skips reset on the first start, at termination, and when it observes a stop request. A connected operation still gets final cleanup even if it never starts.

This sender returns `false` twice and then `true`. The loop connects once, starts three times, and resets twice.

```zig
const Count = struct {
    pub const Values = ex.Values(.{bool});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            round: usize = 1,

            pub fn start(self: *@This()) void {
                self.receiver.setValue(.{self.round == 3});
            }

            pub fn reset(self: *@This()) void {
                self.round += 1;
            }
        };
    }

    pub fn connectInto(_: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
    }
};

_ = try ex.execution.sender.asSender(Count{}).repeatUntil().syncWait(.{});
```

- Preserve the receiver and references established at connection. Explicitly reset reusable children in the parent's `reset()`. A conditional branch may have been skipped, so its hook should tolerate an already ready state.
- Use `pub const reset = deinit;` when both hooks perform the same work. Give `reset()` a separate implementation if final cleanup releases state needed throughout the connection.
- If your operation overwrites a child, restore it inside `reset`. Reusing an operation does not restore a transferred resource. An exhausted future or an admitted owned send reports stopped on another start. Use a factory when each round needs a fresh resource.
- Reuse preserves mutable callback state stored in the operation. Keep progress in caller-owned storage if it must also survive reconnection. See the [repeat tests](../tests/repeat.zig).

## Shared work and scopes

- [`letAsyncScope`](scopes.md) waits for every child to retire. Keep the scope token inside its callback and the work it starts. Release shared resources after the last task in the scope retires.
- `split(allocator)` starts one upstream operation when the first subscriber starts. Every subscriber sees its cached result. Keep a shared owner until each borrowed sender starts. Use `clone()` for a second owner and call `deinit()` once per owner. Any subscriber can request stop of the shared operation.
- `split` cleans up the upstream operation before publishing its cache. Unique handles cannot be shared. Keep the scheduler passed to `splitWithScheduler` alive through upstream cleanup.
- `SimpleCountingScope` tracks associations and `CountingScope` adds cooperative stop (following P3149 + P3815). `close()` closes admission, `requestStop()` requests cancellation, and `join()` waits for associations to retire. Pending joins use the start scheduler in their environment, which `syncWait` provides when absent.
- `spawn(sender, scope.getToken(), env)` creates independently owned work. Supply an allocator and handle the child’s errors and values before spawning.
- `spawnFuture(sender, scope.getToken(), env)` eagerly launches work associated with a scope token and returns a directly composable value-owning one-shot sender delivering its result (supporting `move()` and `deinit()` to cancel and abandon unconsumed futures).
- `associate(sender, scope.getToken())` acquires an association that stays engaged across rounds until final cleanup. Use `move()` for handoff and `deinit()` if you abandon the unconnected sender. Cloning requires a wrapped sender without pre-connect resources. Check `ex.protocol.sender.isCloneable(S)` first. Custom scope tokens and associations are checked via `ex.protocol.scope.isScopeToken` and `ex.protocol.scope.isScopeAssociation`.

See [scope examples and tests](../tests/counting_scope.zig), [shared state tests](../tests/shared.zig), and the [public exports](../src/root.zig).

## I/O handoffs

`fs.open`, `fs.openDir`, `pipe.open`, `pc.listen`, `pc.initiate` and `listener.accept` use the environment allocator to allocate a stable owner. A movable handle carries the pointer and allocator through `retire` or `syncWait`. Keep the allocator alive through final release. For large buffers, transfer a view together with its backing allocation, as in `OwnedReceive`.

Take the handle in a `letValue` factory. Use `defer` for synchronous consumption. If the returned sender needs the resource, move the handle into a stable callback field and return `ex.execution.cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(work, .{})`. Here `work` is an already constructed sender. Its cleanup finishes before the specified action runs, including on error and stop. Use `errdefer` for failures before the factory returns the sender.

`onDeinit` is a zigexec extension. It stores a pointer whose storage the caller keeps alive. The action runs once at final cleanup of a connected operation, even if it never started. Discarding an unconnected sender does not run it. For per-round cleanup, create it inside the `letValue` factory each round. See the [file example](files.md).

`fs.openFile` transfers a small descriptor ticket directly. The caller can take the descriptor into a stable owner after `syncWait`.

```zig
const C = *ex.IoUring;
const File = ex.fs.File(C);
var owner: File = .{};
const open = ex.fs.openFile(ctx, ex.fs.cwd, "/dev/null", .{});
var ticket = ((try open.syncWait(.{})) orelse return)[0];
defer ticket.deinit();
try ticket.take(&owner);
const close: File.Close = owner.close();
_ = try close.syncWait(.{});
```

`owner.view()` borrows a live handle. `owner.close()` returns a sender that closes admission, asks in-flight borrowers to stop, and waits for them to retire before closing the descriptor. Wait for that sender before reusing the owner storage. To give the fd back to raw-fd code, call `owner.release()` after outstanding borrows have retired.

## Choose a lifetime boundary

| Situation | Lifetime boundary |
|---|---|
| Wait for a single ordinary result | `syncWait` |
| Read chunk bytes or a directory entry | Completion and cleanup of the item handler |
| Hand a descriptor to ordinary code | Take the ticket into a stable owner |
| Start independent children during production | An explicit counting scope and a join |
| Free storage used by custom work | Terminal completion followed by operation cleanup |

See the [lifetime tests](../tests/lifetime.zig) for scheduled transfers and the [async I/O tests](../tests/async_io.zig) for handle cleanup.

## Implement a sender

This sender computes its result at start. Calling the receiver is the operation's final access.

```zig
const Number = struct {
    value: i64,
    pub const Values = ex.Values(.{i64});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            value: i64,

            pub fn start(self: *@This()) void {
                self.receiver.setValue(.{self.value});
            }
        };
    }

    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver), .value = self.value };
    }
};

const result = (try ex.execution.sender.asSender(Number{ .value = 7 }).syncWait(.{})).?;
```

For deferred I/O, register cancellation before submitting the request and unregister before publishing the terminal result. If the sender holds resources beyond completion, release them in `deinit()` or return a sender from it. See [the I/O sender](../src/io/sender.zig) and [the cleanup helper](../src/execution/cleanup.zig).

### Timing, affinity and topology

The examples below use `const behavior = ex.protocol.completion_behavior;`.

Query each property independently at compile time. Pass the sender type `S` and the receiver environment type `E`. Use `void` for guarantees that hold in every environment. A sender declares its guarantees in an optional `CompletionBehavior` struct namespace. Missing declarations use the defaults below.

| Query | Return type | Default | Member of `CompletionBehavior` |
|---|---|---|---|
| `behavior.timing(S, E)` | `behavior.Timing` | `.unknown` | `timing` |
| `behavior.affinity(S, E)` | `behavior.Affinity` | `.unknown` | `affinity` |
| `behavior.topology(S, E)` | `behavior.Topology` | `.static` | `topology` |

`timing(S, E)` and `affinity(S, E)` keep guarantees common to all reachable channels. Use `behavior.ChannelOf(S, E, .err)` to query the error path alone. The resulting compile-time namespace exposes `reachable`, `timing` and `affinity`. The other channels are `.value` and `.stopped`. Topology describes the operation as a whole.

| Property | Value | Guarantee |
|---|---|---|
| `timing` | `.synchronous` | Completion happens before `start()` returns. A worker can deliver if the caller joins it before returning. |
| | `.asynchronous` | The calling thread cannot deliver before `start()` returns. Another thread can deliver early. |
| | `.deferred` | Every thread must wait until after `start()` returns to deliver. |
| `affinity` | `.same_thread` | Delivery runs on the thread that called `start()`. |
| | `.same_context` | Delivery stays in the starting execution context, possibly on a different worker. |
| `topology` | `.static` | This layer has a fixed child layout. This covers both sequential `sequence` and concurrent `whenAll`. |
| | `.dynamic` | This layer adds or removes children at runtime, as with `spawn` in `letAsyncScope`. |

The synchronous and asynchronous guarantees follow [P3206R0 §3.1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3206r0.pdf#page=4). Zigexec adds `.deferred` and separate affinity and topology queries. A scheduler that can reject a submission inline cannot claim asynchronous timing based on its success path alone. Leave either timing or affinity at `.unknown` when uncertain.

The `Number` sender above can declare two fixed guarantees and leave topology at its default.

```zig
pub const CompletionBehavior = struct {
    pub const timing: behavior.Timing = .synchronous;
    pub const affinity: behavior.Affinity = .same_thread;
};
```

Each channel inherits common declarations one property at a time. This scheduling operation reports submission failure immediately and checks cancellation only after acceptance.

```zig
pub const CompletionBehavior = struct {
    pub const timing: behavior.Timing = .asynchronous;
    pub const err = struct {
        pub const timing: behavior.Timing = .synchronous;
        pub const affinity: behavior.Affinity = .same_thread;
    };
    pub const stopped = struct {
        pub fn reachable(comptime E: type) bool {
            return E == void or @FieldType(E, "stop_token") != ex.protocol.stop_token.NeverStopToken;
        }
    };
};
```

Here the success path is `.asynchronous`, the error path is `.synchronous`, and aggregate timing is `.unknown`. An omitted channel is potentially reachable. Use a declaration such as `pub const err = .never;` only if every valid execution excludes that channel. Check `!behavior.ChannelOf(S, E, .err).reachable` for this guarantee. A false declaration can remove required synchronization or error storage.

An adaptor that preserves all guarantees can use `pub const CompletionBehavior = behavior.CompletionBehaviorOf(S);`. Forwarding the namespace leaves each property unevaluated until a query needs it.

`behavior.isInline(S, E)` requires synchronous delivery on the calling thread. `behavior.preservesContext(S, E)` accepts either inline delivery or an explicit `.same_context` guarantee.

- A fallible `then` merges upstream errors with callback errors on the success path. `letValue`, `letError` and `letStopped` start their successors only on the selected channel. `sequence` exits on error or stop, and cleanup may change the delivery thread.
- `startsOn` starts its input only after scheduling succeeds. `continuesOn` applies the destination scheduler to every channel. Rejection or stop replaces the upstream result. With `InlineScheduler`, the receiver checks cancellation and forwards directly. Other synchronous schedulers still run and can reject work. Only a hop that can outlive `start()` needs result storage in the operation. `variantSender` merges alternatives per channel.
- `retire` forwards after cleanup. It only saves the result in the operation when `deinit()` returns a sender. A file or socket guard can also need storage while a concurrent stop callback holds the borrow.
- `withStopToken` forwards directly when there is no merge. For two distinct stop sources and a synchronous child, the two registrations and result live in the `start()` frame. Delivery follows callback removal. A child that may outlive `start()` needs persistent storage for a possible merge.
- `bulkChunked` and `bulkUnchunked` with `sequenced` borrow their input for a single lane. An empty range forwards immediately. A nonempty range checks cancellation once before running the lane. Ordinary `bulk` checks before each iteration.
- `whenAll` stores a sole error source’s failure directly. With multiple error sources it uses an atomic first-error claim only when failures can overlap. For an empty success tuple and serialized stops, one stop flag suffices. Unreachable stops need no flag. The first completion in `whenAny` determines the result, and the group still waits for the other branches to retire.
- Both groups count only branches that can outlive their start calls. A plain count suffices when these branches guarantee `.same_thread` and the parent token is unstoppable. Otherwise a parent stop callback or a branch on another thread could release the final reference. Choosing a result and counting arrivals require separate checks.
- Only success can advance `repeat` or `repeatUntil`. When `value` is `.asynchronous` or `.deferred` and `reset()` is absent or returns `void`, the loop starts the next round directly without a trampoline. A synchronous submission failure can still end the loop. A reset sender can complete inline, so the loop keeps the trampoline to bound stack depth in that case.
- A worker can deliver an asynchronous result before `start()` returns. In this case the starting thread advances the loop after the call returns. The callback takes over directly when every reachable channel guarantees `.deferred` or the sender guarantees both `.asynchronous` and `.same_thread`. Synchronous children need a handoff only for final cleanup that can suspend.
- With `.same_thread` delivery, `syncWait` skips waiting for the cleanup submission to return and still drives its private loop. `.affine()` skips the return hop for inline delivery or `.same_context`. The same thread can deliver later in a different execution context.
- Topology is local. Each connection inside a dynamic server scope can run a separate static loop. `whenAll` subscribes once to the parent and lets its branches respond individually within a private cancellation domain.
- For stoppable static loops that may suspend, `repeat` registers a parent callback on first use of its slot. `StopCallback.initIn(env, context, callback)` registers independently if the slot is busy. A `false` return means the slot has stopped, so skip submission or forward stop. After successful registration call `deinit()` before delivery. Change sources with `env.withStopToken(...)` to drop the old slot. Plain `StopCallback.init(token, ...)` remains available.
