# Sender composition

**English** · [简体中文](combinators.zh-CN.md) · [Home](../README.md)

A sender describes one execution. Its completion carries a success tuple, an error, or a stopped signal. Use `syncWait` to run it from a synchronous boundary. The return value is the success tuple, `null` for stopped, or an error.

## Values and continuations

`just(42)` sends one value, `just(.{ a, b })` sends two, and `just(.{})` sends an empty tuple. Untyped integers and floats use `i64` and `f64`. Use `@as` when the downstream expects another type.

| Operation | Behavior |
|---|---|
| `then(Callback, captures)` | Invoke the callback with the success values. A returned value becomes the next success value, `void` gives an empty tuple, and an error goes to the error channel. |
| `letValue(Factory, captures)` | Invoke a factory on success and run its returned sender. The factory may return an error instead. |
| `letValue(sender, .{})` | Start a prebuilt sender after upstream success. |
| `letValue(ex.upstream().…, .{})` | Bind downstream operations to the nearest `letValue` input. |
| `uponError` / `uponStopped` | Recover through a callback on the corresponding completion channel. |
| `letError` / `letStopped` | Recover through a sender returned by a factory. |

A callback struct declares `pub fn call(self, ...)` or `callTuple(self, args)`. The second argument to `then` or `letValue` initializes its captured fields. The completion tuple supplies the remaining arguments. Use `ex.Fn(function)` for a plain function and `ex.bind(function, captures)` to bind leading arguments. Callbacks run after start.

Use local inference for expressions. Sender types such as `ex.Just(.{i64}).Then(Double)` fit return declarations and fields. `ex.meta.ValuesOf`, `OperationOf`, and `ReturnOf` can inspect concrete types at compile time. See [type examples](../tests/type_api.zig) and the [parallel pipeline](../examples/pipeline.zig).

## Scheduling and concurrency

- `startsOn(scheduler)` schedules the start. `continuesOn(scheduler)` schedules delivery of the upstream completion. Use `schedule` for an explicit scheduler step.
- `whenAll(.{ a, b })` returns a single tuple containing the children’s success values in argument order. Failure or stop requests cancellation of the siblings and waits for them to retire.
- `whenAny` takes a tuple or named struct of senders. Successful completion yields one tagged union holding the winning branch’s tuple. If the winner errors or stops, that signal is forwarded instead. The race waits for the other branches to retire. Named fields make result switches easier to read.
- `repeat()` restarts an empty-success sender until it errors or stops. `repeatUntil()` restarts a sender that returns `false` and completes with an empty tuple on `true`. Each round cleans up before its operation storage is reused. For synchronous loops, `setRepeatInlineRounds` tunes the work done per trampoline frame.

For work shared by multiple subscribers, see [shared senders and scope ownership](lifetimes.md#shared-work-and-scopes). For timeouts, see [async I/O](io_uring.md#timers-and-blocking-work).
