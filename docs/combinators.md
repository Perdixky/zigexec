# Sender composition

**English** · [简体中文](combinators.zh-CN.md) · [Documentation](README.md)

A sender describes one execution. Its completion carries a success tuple, an error, or a stopped signal. Use `syncWait` to run it from a synchronous boundary. The return value is the success tuple, `null` for stopped, or an error.

## Values and continuations

`just(42)` sends one value, `just(.{ a, b })` sends two, and `just(.{})` sends an empty tuple. Untyped integers and floats use `i64` and `f64`. Use `@as` when the downstream expects another type.

| Operation | Behavior |
|---|---|
| `then(Callback, captures)` | Invoke the callback with the success values. A returned value becomes the next success value, `void` gives an empty tuple, and an error becomes the failure case of the result. |
| `letValue(Factory, captures)` | Invoke a factory on success and run its returned sender. The factory may return an error instead. |
| `letValue(sender, .{})` | Start a prebuilt sender after upstream success. |
| `uponError` / `uponStopped` | Recover through a callback on the corresponding completion channel. |
| `letError` / `letStopped` | Recover through a sender returned by a factory. |

## Functions and callback structs

`then`, `letValue` and `bulk` take a function or a **struct type** followed by its captures. Use `.{}` for no captures. Both senders below produce `6` when started.

```zig
fn time(y: u32, x: u32) u32 {
    return x * y;
}
const Time = struct {
    y: u32,
    pub fn call(self: @This(), x: u32) u32 {
        return x * self.y;
    }
};

const input = ex.just(@as(u32, 3));
const by_fn = input.then(time, .{2});
const by_type = input.then(Time, .{2});
```

- A function receives captures first, then upstream values. Here `time(2, 3)` uses the declared `u32` type for `2`. For `anytype` parameters, untyped integers and floats default to `i64` and `f64`.
- For a struct, pass `Time` directly. The tuple initializes fields in declaration order. You can also name fields with `.{ .y = 2 }`. The callback receives upstream values after `self`.

In a type declaration, use `.Then(time, .{u32})` for the function and `.Then(Time, .{})` for the struct, whose fields already specify the capture types. Use `.{}` for functions without captures and senders.

Use local inference for sender types. Sender types such as `ex.Just(.{i64}).Then(Double, .{})` fit return declarations and fields. `ex.meta.ValuesOf`, `OperationOf`, and `ReturnOf` can inspect concrete types at compile time. See [type examples](../tests/type_api.zig) and the [parallel tasks](../examples/when_all.zig).

## Ordered steps and runtime choices

`ex.sequence(.{ a, b, c })` runs three independent steps in order and concatenates the success tuples of all steps. Only `a` connects initially. After each intermediate success, the sequence releases unused unique handles and waits for cleanup before connecting and starting the next step. Two steps can therefore acquire the same permit in turn. Use `letValue` when the next step needs the previous result or must borrow its resources.

- An error or stop skips the remaining steps and releases their pre-connect resources. The final step can lend its result until outer cleanup.
- An empty sequence is equivalent to `just(.{})`. A single step passes through. If the last step has a known success scheduler, `getCompletionScheduler` returns it.
- To check cancellation between steps, use `ex.sequence(.{ prepare, ex.unlessStopRequested(), work })`. The check runs once at start. It cannot skip code that already ran while building the tuple. To defer computation, use `ex.unlessStopRequested().then(compute, .{})`.

A factory can use a tagged union to choose between different sender types at runtime. Both branches below declare an `i64` success value, so `(try lookup(42).syncWait(.{})).?[0]` gives `42` directly.

```zig
const Lookup = union(enum) {
    cached: ex.Just(.{i64}),
    missing: ex.JustError(.{i64}),
};

fn lookup(value: ?i64) ex.VariantSender(Lookup) {
    const branch: Lookup = if (value) |n|
        .{ .cached = ex.just(n) }
    else
        .{ .missing = ex.justError(ex.Values(.{i64}), error.CacheMiss) };
    return ex.variantSender(branch);
}
```

`variantSender` connects and starts only the selected branch. If success tuples differ, it uses the same rule as `whenAny`, naming each tuple type after its first field. Errors and stops pass through. Repetition resets only the selected branch. See the [composition tests](../tests/sequence.zig) and [echo example](../examples/async_echo.zig).

## Scheduling and concurrency

- `startsOn(scheduler)` schedules the start. `continuesOn(scheduler)` schedules delivery of the upstream completion. Use `schedule` for an explicit scheduler step.
- `work.on(scheduler)` starts the whole operation on the given scheduler and returns to the caller's start scheduler.
- `work.affine()` delivers completion on the start scheduler. Another thread can wake a pending operation even without `startsOn`. Guaranteed inline or same-context delivery skips the return hop. See the [completion behaviour query](lifetimes.md#optional-completion-behaviour-query).
- `whenAll(.{ a, b })` returns a single tuple containing the children’s success values in argument order. Failure or stop requests cancellation of the siblings and waits for them to retire. Both `whenAll` and `whenAllWithVariant` require at least two senders. Use `just(.{})` for an empty operation. Use a single sender directly or call `.intoVariant()` to group its tuple. When every child guarantees synchronous completion, the caller joins the results without an atomic arrival count.
- `whenAny` takes a tuple or named struct of senders. Branches with a common success tuple forward it directly. For distinct success tuples Zig uses a tagged union with one variant per signature, named after its first branch. If the winner errors or stops, that signal is forwarded instead. A prior stop skips all starts. An external stop requested before the last arrival overrides the saved winner. Named fields make result switches easier to read.
- `repeat()` restarts an empty-success sender until it errors or stops. `repeatUntil()` restarts a sender that returns `false` and completes with an empty tuple on `true`. The loop reuses the connected operation by default and calls its optional [`reset()` hook](lifetimes.md#reusing-an-operation-in-repeat) before another round. For synchronous loops, `setRepeatInlineRounds` tunes the work done per trampoline frame.

For work shared by multiple subscribers, see [shared senders and scope ownership](lifetimes.md#shared-work-and-scopes). For timeouts, see [deadlines](coordination.md#deadlines).

## Transform a value or start more work

Use a callback with captured state to configure an execution step. In this example, the callback captures `20`, reads `21` from upstream, and produces `41`.

```zig
const Add = struct {
    amount: i64,
    pub fn call(self: @This(), value: i64) i64 {
        return value + self.amount;
    }
};
const value = (try ex.just(21).then(Add, .{20}).syncWait(.{})).?[0];
```

Use a factory when the input determines which sender to run. For example, the short transfer result can determine the slice for the next write. The runnable [file example](../examples/io_uring.zig) uses that pattern to read back the exact number of bytes reported by a write. For factory captures that lend buffers to an asynchronous child, see [operation storage](lifetimes.md#stable-operation-storage).


```zig
const DoubleLater = struct {
    pub fn call(_: @This(), input: i64) ex.Just(.{i64}) {
        return ex.just(input * 2);
    }
};
const result = (try ex.just(20)
    .letValue(DoubleLater, .{})
    .then(Add, .{})
    .syncWait(.{})).?[0];
```

The factory starts a sender that produces `40`. The following `then` increases it to `41`.

A callback can return a tuple as a single result. Use a subsequent callback with one tuple-typed parameter to consume it. A success with several separate parameters originates from a sender such as `just(.{ a, b })` or `whenAll`. Compare the result shapes in this table.

| Expression | Success arguments |
|---|---|
| `ex.just(.{})` | None |
| `ex.just(.{@as(i64, 7), true})` | An `i64` and a `bool` |
| `ex.whenAll(.{ ex.just(7), ex.just(true) })` | An `i64` and a `bool` |
| `ex.whenAny(.{ .value = ex.just(7), .fallback = ex.just(true) })` | One union with `.value` and `.fallback` variants |

## Read a race result

```zig
const race = ex.whenAny(.{
    .number = ex.just(42),
    .fallback = ex.just(false),
});
if (try race.syncWait(.{})) |values| {
    switch (values[0]) {
        .number => |tuple| std.debug.print("number: {d}\n", .{tuple[0]}),
        .fallback => |tuple| std.debug.print("fallback: {}\n", .{tuple[0]}),
    }
}
```

The branches above complete synchronously. For parallel work, place `startsOn(pool.getScheduler())` on the branches that should run on workers. The [parallel square-and-sum example](../examples/when_all.zig) shows how to combine independent work with a final aggregation.

## Recover on the intended channel

Return an error from `then` or a factory to signal failure. For a failed operation, use `uponError` when a plain value completes recovery and `letError` when recovery requires another sender. Handle stopped explicitly with `uponStopped` or `letStopped` when it calls for distinct behavior. A timeout from [`time.withTimeout`](coordination.md#deadlines) produces an error result. An external stop observed when the branches finish takes precedence over the saved result.
