# Execution and ownership

**English** · [简体中文](lifetimes.zh-CN.md) · [Documentation](README.md)

Keep three lifetimes separate. A sender describes **what to run**, a connected operation owns **execution state**, and a successful receiver may own **the result**. A request to stop does not end any of these lifetimes by itself.

## Environment and cancellation

Use `syncWait(.{})` for work with no extra environment requirements. Pass `.{ .allocator = allocator }` for tasks that allocate through their environment. `readEnv()` and `readAllocator()` expose the environment to a pipeline. APIs such as `IoUring.init` and `split` take their own allocator, whose lifetime extends through release of those resources.

For cancellation, keep a `StopSource` at a stable address, pass its token in the environment or through `withStopToken`, and call `requestStop()`. Stop is cooperative. Keep data and operation storage alive until completion and cleanup. Deinitialize the source after stop callbacks and stop requests have finished.

Stop callbacks may run synchronously during registration or on the thread that requests stop. Removing a callback waits for an invocation on another thread. For custom receivers that cannot be cancelled, use `UnstoppableEnv` to omit stop callback storage.

## Stable operation storage

A custom sender declares `Values`, `Operation(R)` and `connectInto(out, receiver)`. The receiver supplies `getEnv()`, `setValue(self, result: Errors!ex.ValueRef(Values)) void` and `setStopped()`. Both success and failure complete the operation through the argument to `setValue`. Cancellation has its own terminal signal.

```zig
const Receiver = struct {
    const Values = ex.Values(.{i32});
    outcome: ?(error{Invalid}!i32) = null,

    pub fn getEnv(_: *@This()) ex.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(self: *@This(), result: error{Invalid}!ex.ValueRef(Values)) void {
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

Use `ex.TypedReceiver(Values, R)` in the operation. Call `self.receiver.setValue(&self.output)` for success or `self.receiver.setValue(error.Invalid)` for failure. An existing `Errors!ex.ValueRef(Values)` goes straight into the same call. A generic forwarding receiver can take `result: anytype` to preserve its error set. A receiver that takes ownership by value can take `Errors!Values`.

Manual connection consumes a mutable sender. Connect at the final address, then start the operation.

```zig
var sender = ex.just(@as(i32, 42));
var receiver = Receiver{};
var operation: ex.Connection(@TypeOf(sender), @TypeOf(&receiver)) = undefined;
ex.connectInto(&operation, &sender, &receiver);
operation.start();
operation.deinit();
```

`ex.connectInto` rejects a sender passed by value or through `*const S`. The operation takes ownership at connection time. Calling `sender.connectInto(&child, receiver)` on the fluent facade also consumes the sender. Custom implementations still declare `pub fn connectInto(self: Self, out: anytype, receiver: anytype) void`. They receive an already owned `self`.

- If the sender implements `pub fn move(self: *Self) Self`, connection calls it once. To support `defer sender.deinit()`, leave the original variable empty and safe to destroy, as `associate` and `spawnFuture` do.
- Without a hook, the framework takes the value and sets the source to `undefined`. Reinitialize it before reading, reconnecting or destroying it. Zig cannot enforce this or invalidate earlier copies. For a second connection construct another sender or call `clone()` before the move if supported.
- By-value APIs such as `then`, `syncWait` and `spawn` still accept temporaries. They cannot clear the caller's variable. Use `sender.move().syncWait(.{})` to transfer a named resource owner explicitly. For a call such as `spawn` that can fail before connection, keep the caller's error cleanup armed until ownership transfers on success.

For runtime fields, give the operation an `output: Values = undefined` field and call `self.receiver.setValueInto(&self.output, .{value})`. This keeps the tuple address stable and avoids the tuple reference issue in [Zig 37975](https://codeberg.org/ziglang/zig/pulls/37975). Use `setValue(&self.output)` directly when a stable tuple already exists.

Keep the connected operation immovable from connection through cleanup. Completion may destroy its storage. Signal exactly one terminal result and make the callback the final access to the completed operation. Success values usually borrow operation storage. Tuples containing owned values use mutable `ex.ValueRef(Values)`, so a receiver can call `ex.moveValue`. A by-value receiver receives the relocated result.

When managing a connection directly, call `cleanupOperation(&operation, continuation)` after consuming the result and before releasing or reusing storage. Cleanup may be asynchronous. `syncWait` takes the success result before driving the caller-thread run loop through cleanup. Pointers and slices still refer to their original storage.

Call `ex.discardSender(&sender)` once to abandon an unconnected sender. After `connectInto`, the operation owns all resources, even if it never starts. Its cleanup must detach them before calling the continuation, which may immediately destroy the operation. A synchronous cleanup hook can accept a generic callback. An asynchronous hook can store a two-word `ex.CleanupContinuation` made with `init(self, resumeFn)`.

For synchronous hooks, `ex.cleanupOperations(.{ &a, &b }, after)` runs them in order. When hooks need to save the next step, keep the sequence and both operations at stable addresses until `after.run()`. The sequence stores the final callback by value and requires no allocator.

```zig
var sequence = ex.cleanupSequence(.{ &a, &b }, after);
sequence.start();
```

## Unique success values

`ex.meta.containsOwned(T)` checks for unique handles inside tuples, structs, arrays, optionals, error unions and unions. It detects ordinary result types with `move(*T) T` or `deinit(*T) void` automatically. It also recognizes `owned_value` and `channel_owned`. A pointer borrows its target. Use tagged unions so cleanup can select the active field.

- Passing a handle to `just` transfers it to a one-shot sender. Use `ex.justMove(&handle)` to clear the old owner. An unstarted operation or discarded sender releases it.
- On success the receiver owns each handle, even though it borrows the tuple storage. A consuming callback such as `then` or a `letValue` factory must forward or release each handle, including on error. A `bulk` callback only borrows the values for each iteration. The final receiver gets them on success.
- If `whenAll` fails or stops, it releases successful siblings' handles. `whenAny` and deadlines release losing handles and release the winner if cancellation suppresses delivery. `split` rejects unique results. Consume them before sharing or use a one-shot ticket.
- Passing a sender to `spawnFuture` transfers ownership on success. A closed scope returns a stopped future and discards the input. A returned error leaves the sender with the caller. Abandoning the future also releases an undelivered result.

See the [ownership tests](../tests/ownership.zig) for examples.

## Custom struct methods

| Method | Implemented by | Contract |
|---|---|---|
| `call(self, ...)` | Stateful callback | A combinator invokes it with bound arguments and upstream values. A plain function also works. |
| `reset(self: *Self) void` | Reusable operation | Optional. Prepare local state synchronously before the next round. |
| `deinit(self: *Self) void` | Operation or value with synchronous resources | Release resources still owned by the object. Omit the hook when there is nothing to release. |
| `deinitAsync(self: *Self, after)` | Operation needing asynchronous teardown | Call `after.run()` once teardown finishes. |
| `move(self: *Self) Self` | Sender or owned value | Optional. Transfer ownership to the returned value. |

On relocation, the library calls `move()` when supplied. Otherwise a raw move leaves the source slot `undefined` or clears an optional to `null`. Never run `deinit()` on uninitialized storage. `ex.justMove(&value)` transfers a value or nested tuple into a one-shot sender.

The success payload `ex.ValueRef(Values)` is `*const Values` for plain results and `*Values` for tuples containing unique resources. A consuming receiver can call `ex.moveValue(values)` after checking the result.

A custom combinator lists owned child fields with `pub const deinit_children = .{"child"};`. The local hook runs first, followed by children in declaration order. Use `ex.DeinitStorage(.{ ChildA, ChildB })` for a plan that can suspend between child hooks. Legacy `cleanup(after)` hooks remain supported.

### Reusing an operation in repeat

`repeat()` and `repeatUntil()` connect once by default. **Reset and final cleanup are independent.** The framework checks the type returned by `Operation(R)` at compile time.

| Operation hooks | Next round | End of connection |
|---|---|---|
| Neither | Call `start()` directly | No local cleanup |
| Only `reset()` | Call `reset()`, then `start()` | No local cleanup |
| Only `deinit()` | Call `start()` directly | Call `deinit()` once |
| Both | Call `reset()`, then `start()` | Call `deinit()` once |

The asynchronous hook `deinitAsync(after)` and legacy `cleanup(after)` follow the same final cleanup timing. Implement `pub fn reset(self: *@This()) void` to rewind a cursor or release per-round resources. If preparation suspends, implement `pub fn reset(self: *@This(), after: ex.CleanupContinuation) void` and call `after.run()` exactly once when ready. Make that call your last access to the operation. The loop checks for cancellation again before starting. Reset cannot fail, start a round or signal the receiver.

Each `start()` ends with exactly one call to `setValue(result)` or `setStopped()`. Retire any callbacks that can access the round’s storage before signaling, and make the signal your last access to `self`. The loop owns the operation. It consumes the result, waits for the child’s `start()` to return, and checks for stop before preparing another round. It skips reset on the first start, at termination, and when it observes a stop request. A connected operation still gets final cleanup even if it never starts.

This sender returns `false` twice and then `true`. The loop connects once, starts three times, and resets twice.

```zig
const Count = struct {
    pub const Values = ex.Values(.{bool});

    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.TypedReceiver(Values, R),
            round: usize = 1,
            output: Values = undefined,

            pub fn start(self: *@This()) void {
                self.receiver.setValueInto(&self.output, .{self.round == 3});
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

_ = try ex.asSender(Count{}).repeatUntil().syncWait(.{});
```

- Reset only local state. Preserve the receiver and any references established at connection. The framework runs the local hook first, then resets fixed children in `deinit_children` order, including tuple elements. A conditional branch may have been skipped, so its hook should tolerate an already ready state.
- If reset and final cleanup release exactly the same local resource, use `pub const reset = deinit;`. For example, [`acquirePermit()`](../src/sync/root.zig) returns any untaken permit before the next acquire. If `deinit()` also releases state needed throughout the connection, give `reset()` a separate implementation.
- If your operation overwrites a child, restore it inside `reset`. A hook may call `deinit` explicitly or use `pub const reset = deinitAsync;` for identical asynchronous work. Reusing an operation does not restore a transferred resource. An exhausted future or an admitted owned send reports stopped on another start. Use a factory when each round needs a fresh resource.
- Reuse preserves mutable callback state stored in the operation. Keep progress in caller-owned storage if it must also survive reconnection. See the [repeat tests](../tests/repeat.zig).

## Shared work and scopes

- [`letAsyncScope`](scopes.md) keeps upstream resources alive until every child retires. A canceled future observer may return before an uncooperative child. Join the scope before freeing its storage.
- `split(allocator)` starts one upstream operation when the first subscriber starts. Every subscriber sees its cached result. Keep a shared owner until each borrowed sender starts. Use `clone()` for a second owner and call `deinit()` once per owner. Any subscriber can request stop of the shared operation.
- The final reference triggers upstream cleanup. A successful subscription that carries an I/O handoff slot retains the shared state until the subscription is cleaned up. The handoff can be taken once across all subscriptions. `splitWithScheduler` supplies a start scheduler to the upstream. Keep that scheduler alive through upstream cleanup.
- `SimpleCountingScope` tracks associations and `CountingScope` adds cooperative stop (following P3149 + P3815). `close()` closes admission, `requestStop()` requests cancellation, and `join()` waits for associations to retire. Pending joins use the start scheduler in their environment, which `syncWait` provides when absent.
- `spawn(sender, scope.getToken(), env)` creates independently owned work. Supply an allocator and handle the child’s errors and values before spawning.
- `spawnFuture(sender, scope.getToken(), env)` eagerly launches work associated with a scope token and returns a directly composable value-owning one-shot sender delivering its result (supporting `move()` and `deinit()` to cancel and abandon unconsumed futures).
- `associate(sender, scope.getToken())` acquires an association that stays engaged across rounds until final cleanup. Use `move()` for handoff and `deinit()` if you abandon the unconnected sender. Cloning requires a wrapped sender without pre-connect resources. Check `ex.meta.isCloneable(S)` first. Custom scope tokens and associations are checked via `meta.isScopeToken` and `meta.isScopeAssociation`.

See [scope examples and tests](../tests/counting_scope.zig), [shared state tests](../tests/shared.zig), and the [public exports](../src/root.zig).

## I/O handoffs

Prefer resource-owning senders (`fs.open`, `fs.openDir`, `pipe.open`, `pc.listen`, `pc.initiate`, `listener.accept`, `sync.channel`). They deliver borrowed views marked `borrowed_result` on the value channel and close asynchronously at `.retire()` or outer cleanup; `syncWait` and `retire` reject escaping views at compile time. Independently acquired tickets can still be handed downstream.

Explicit acquisition senders such as `fs.openFile` transfer ownership through a value result. A value can provide `move()` for custom relocation. `syncWait` checks at compile time that its result has no outstanding I/O tickets. In this example the owner survives the call to `syncWait`.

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

For deferred I/O, register cancellation before submitting the request and unregister before publishing the terminal result. If the sender holds resources beyond completion, use `deinit()` for synchronous release or call `after.run()` from `deinitAsync(after)` once teardown finishes. See [the I/O sender](../src/io/sender.zig) and [the cleanup helper](../src/execution/cleanup.zig).

### Optional completion behaviour query

A custom sender can omit this query. At compile time, `ex.meta.getCompletionBehaviour(S, E)` returns an `ex.CompletionBehaviour` for sender type `S` and receiver environment type `E`. The default is `.{ .timing = .unknown, .affinity = .unknown, .topology = .static }`. Timing and affinity guarantees must cover success, error and stop.

| Field | Value | Guarantee |
|---|---|---|
| `timing` | `.synchronous` | Completion happens before `start()` returns. A worker can deliver if the caller joins it before returning. |
| | `.asynchronous` | The calling thread cannot deliver before `start()` returns. Another thread can deliver early. |
| | `.deferred` | Every thread must wait until after `start()` returns to deliver. |
| `affinity` | `.same_thread` | Delivery runs on the thread that called `start()`. |
| | `.same_context` | Delivery stays in the starting execution context, possibly on a different worker. |
| `topology` | `.static` | This layer has a fixed child layout. This covers both sequential `sequence` and concurrent `whenAll`. |
| | `.dynamic` | This layer adds or removes children at runtime, as with `spawn` in `letAsyncScope`. |

The synchronous and asynchronous guarantees follow [P3206R0 §3.1](https://www.open-std.org/jtc1/sc22/wg21/docs/papers/2025/p3206r0.pdf#page=4). Zigexec adds `.deferred` and separate affinity and topology fields. A scheduler that can reject a submission inline cannot claim asynchronous timing based on its success path alone. Leave either timing or affinity at `.unknown` when uncertain.

The example above can declare `pub const completion_behaviour: ex.CompletionBehaviour = .inline_completion;`, shorthand for `.{ .timing = .synchronous, .affinity = .same_thread }`. For environment-dependent behaviour implement `pub fn getCompletionBehaviour(comptime E: type) ex.CompletionBehaviour`. When `E == void`, report only guarantees that hold in every environment. The result is a struct. Use `info.isInline()` to check for inline delivery or inspect `info.timing` separately.

- `then` forwards all three fields. `startsOn` combines the schedule step with the child. `sequence` and `letValue` also account for intermediate cleanup that can suspend. Calling a factory at runtime can still produce a fixed child layout.
- `repeat` can omit its thread handoff for synchronous completion when cleanup cannot suspend. `.affine()` skips the return hop for inline delivery or `.same_context`. The same thread can deliver later in a different execution context.
- Topology is local. Each connection inside a dynamic server scope can run a separate static loop. `whenAll` subscribes once to the parent and lets its branches respond individually within a private cancellation domain.
- For stoppable static loops that may suspend, `repeat` registers a parent callback on first use of its slot. `StopCallback.initIn(env, context, callback)` registers independently if the slot is busy. A `false` return means the slot has stopped, so skip submission or forward stop. After successful registration call `deinit()` before delivery. Change sources with `env.withStopToken(...)` to drop the old slot. Plain `StopCallback.init(token, ...)` remains available.
