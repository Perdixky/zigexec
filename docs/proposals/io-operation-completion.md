# Operation completions for std.Io

Some callers already supply the function to run when I/O finishes. For these callers, add an optional `Io.CompletionPort` that accepts an operation and a caller-owned completion record. A host-owned `Io.CompletionDriver` delivers the result on its driver thread. Each accepted submission has its own cancellation key and receives one terminal callback as the driver makes progress. At callback entry the caller may reuse the borrowed storage.

The proposal targets the Zig 0.17 series and uses the 0.17.0 release as its API baseline. Library functions still take a concrete `std.Io` and return their ordinary values and error sets. A consumer opts in to explicit completion at an operation boundary. The names and signatures below describe the proposed API. [Zig 0.17.0 std.Io](https://ziglang.org/documentation/0.17.0/std/#std.Io) · [Zig’s rationale for concrete interfaces](https://ziglang.org/download/0.15.1/release-notes.html#Motivation)

## Motivation

### Streaming audio from a game’s asset file

FMOD's native audio engine lets a game install a custom asynchronous file system. Suppose two music streams need different regions of the same asset file. For each read, FMOD passes the game an `FMOD_ASYNCREADINFO` containing the file handle, offset, byte count, destination buffer, and a `done` function pointer. The game can queue the request and return `FMOD_OK`. Later it fills that request's buffer, sets `bytesread`, and calls `info->done(info, result)`. FMOD can consume either completed read while the other is still pending. Returning from the first call accepts work. Calling `done` hands the completed buffer back. [FMOD asynchronous file reads](https://www.fmod.com/docs/2.04/api/core-api-system.html#fmod_file_asyncread_callback) · [FMOD deferred file reading](https://www.fmod.com/docs/2.04/api/loading-and-playing-sounds-in-the-core-api.html)

Both versions below start at the same point. FMOD's read hook has put a stable `Request` in the game's inbox and returned `FMOD_OK`. The file-service thread dequeues it. The request holds an open `file`, the requested `offset`, and a slice `buffer` over FMOD's destination. Both versions use the same small binding helper to hand the buffer back.

```zig
// Method on Request. FmodResult and info.done stand for the game's C bindings.
fn finish(r: *Request, count: usize, status: FmodResult) void {
    const info = r.info;
    info.bytesread = @intCast(count);
    info.done(info, status);
}
```

#### Before — Zig 0.17 task per read

```zig
fn dispatch(io: Io, group: *Io.Group, r: *Request) void {
    group.concurrent(io, readFile, .{ io, r }) catch |err|
        r.finish(0, toFmodError(err));
}

fn readFile(io: Io, r: *Request) void {
    const n = r.file.readPositionalAll(io, r.buffer, r.offset) catch |err|
        return r.finish(0, toFmodError(err));
    r.finish(n, if (n == r.buffer.len) .ok else .file_eof);
}
```

`readPositionalAll` loops across short reads. The task that called it gets the byte count and calls `done` itself. The service owns the group and joins it at shutdown. A game with a fixed worker pool can enqueue the same `readFile` routine there. [Zig 0.17.0 positional reads](https://ziglang.org/documentation/0.17.0/std/#std.Io.File.readPositionalAll) · [Zig 0.17.0 task groups](https://ziglang.org/documentation/0.17.0/std/#std.Io.Group)

#### After — submit the read from the existing file-service loop

The driver calls `pending.submitNext()` when it dequeues the request. The offset within the request and the one-element vector live in its stable record across driver turns.

```zig
const PendingRead = struct {
    request: *Request,
    port: Io.CompletionPort,
    filled: usize = 0,
    vectors: [1][]u8 = undefined,
    completion: Io.Completion = undefined,
    key: ?Io.CancelKey = null,

    fn submitNext(p: *PendingRead) void {
        const r = p.request;
        if (p.filled == r.buffer.len) return r.finish(p.filled, .ok);

        p.vectors[0] = r.buffer[p.filled..];
        p.completion = .{
            .operation = .{ .file_read_positional = .{
                .file = r.file,
                .data = &p.vectors,
                .offset = r.offset + p.filled,
            } },
            .callback = onRead,
        };
        p.key = p.port.submit(&p.completion) catch |err|
            return r.finish(0, toFmodError(err));
    }

    fn onRead(c: *Io.Completion, outcome: Io.CompletionOutcome) void {
        const p: *PendingRead = @fieldParentPtr("completion", c);
        p.key = null; // The driver retired this submission before dispatch.
        const result = outcome catch |err| return p.request.finish(0, toFmodError(err));
        const n = result.file_read_positional catch |err| return p.request.finish(0, toFmodError(err));
        if (n == 0) return p.request.finish(p.filled, .file_eof);
        p.filled += n;
        p.submitNext();
    }
};
```

If the backend returns 3072 bytes and then zero for a 4 KiB request, both versions report 3072 bytes and EOF to FMOD exactly once. In the first, the task stays alive across the short read and the subsequent zero-byte read. In the second, `poll` dispatches two operation completions. The driver can service other requests between them. The callback version makes the short-read loop explicit and keeps many outstanding reads on one driver without starting a Zig task for each. A backend can still use workers for blocking file I/O.

Here the driver owns `PendingRead.key` and serializes cancellation commands posted by other threads. Both sketches use the game's `toFmodError` mapping and report an error to the already accepted FMOD request if task creation or port admission fails. The surrounding adapter owns synchronization with FMOD's cancel hook and keeps the file-service thread independent of any thread blocked inside FMOD. [FMOD completion results](https://www.fmod.com/docs/2.04/api/core-api-system.html#fmod_file_asyncdone_func)

Cancellation shows why the lifetime boundary matters. FMOD requires its async-cancel handler to relinquish every reference to the request before returning. The adapter must coordinate with its file-service thread. For an in-flight read it can request cancellation by key, then wait for the driver to retire the read and the adapter to release the FMOD request. The cancel handler cannot simply fire a stop request and return. [FMOD async cancellation](https://www.fmod.com/docs/2.04/api/core-api-system.html#fmod_file_asynccancel_callback)

A batch adapter provides another comparison point. Adding positional reads to `Io.Batch` would let it collect results by index. The adapter would map indices back to FMOD requests and arrange individual cancellation within the service, since `Batch.cancel` acts on the whole batch. [Zig 0.17.0 Batch](https://ziglang.org/documentation/0.17.0/std/#std.Io.Batch)

## Public interface and ownership

The declarations are grouped by their containing type. A configured runtime provisions capacity and backend storage and binds a driver to a thread before exposing its port. Callers that already own a scheduler can install a host wake hook at that point.

```zig
// In Io
pub const CompletionOutcome = Io.Cancelable!Io.Operation.Result;
pub const Completion = struct {
    operation: Io.Operation,
    userdata: ?*anyopaque = null,
    callback: *const fn (*Completion, CompletionOutcome) void,
};
pub const SubmitError = error{ UnsupportedOperation, QueueFull, QueueClosed };
pub const PollResult = struct {
    delivered: usize,
    outstanding: usize,
    needs_poll: bool,
};
pub const WaitPlan = union(enum) {
    run_again,
    may_sleep: ?Io.Clock.Timestamp, // Earliest .awake deadline, or null.
};
pub const HostWake = struct {
    userdata: ?*anyopaque,
    notify: *const fn (?*anyopaque) void,
};

pub fn completionPort(io: Io) ?CompletionPort;

// In Io.CompletionPort
pub fn submit(port: CompletionPort, record: *Completion) SubmitError!CancelKey;
pub fn requestCancel(port: CompletionPort, key: CancelKey) void;

// In Io.CompletionDriver
pub fn waker(driver: *CompletionDriver) CompletionWaker;
pub fn poll(driver: *CompletionDriver, callback_budget: usize) PollResult;
pub fn prepareWait(driver: *CompletionDriver) WaitPlan;
pub fn wait(driver: *CompletionDriver, deadline: ?Io.Clock.Timestamp) Io.UnexpectedError!void;
pub fn closeAdmission(driver: *CompletionDriver) void;

// In Io.CompletionWaker
pub fn wake(handle: CompletionWaker) void;
```

| Handle | Who receives it | Thread and lifetime |
| --- | --- | --- |
| `CompletionPort` | Libraries borrowing the configured `Io`. Repeated lookups on that binding identify the same port, including from other threads. The default vtable lookup returns `null`. | `submit` runs on the bound driver thread. Any thread may call `requestCancel` while it holds a live port. |
| `CompletionDriver` | The application or runtime that provisions the port. Driver acquisition and host hook installation belong to backend initialization. | One owner drives the queue, controls admission, and tears it down. Driver methods run on its bound thread, outside completion callbacks. |
| `CompletionWaker` | Producers to which the driver owner explicitly gives a borrowed wake handle. | Any thread can signal a live waker. Producers publish work to the scheduler’s own inbox before signaling it. |

A runtime with several loop threads can provision a separate binding for each. A library holding a port for a different thread posts its submission through that port’s scheduler. A component that unloads cancels and settles its own submissions. Closing admission affects every consumer sharing the port.

## Admission, execution, and delivery

| Boundary | Guarantee |
| --- | --- |
| Rejection | `submit` returns an admission error. The backend retains no references, performs no operation, and owes no callback. The record can be reused immediately. |
| Acceptance | `submit` reserves one slot and returns a key. A worker, kernel, or later driver turn may execute the operation. An immediately ready result also waits for `poll` after `submit` returns. |
| Ready | The backend holds the result for the recipient until dispatch. The record still occupies its admission slot. A late cancel preserves an already determined result. |
| Delivery | Immediately before invoking the callback, the driver retires the key and releases capacity. All kernel, worker, and cancellation accesses to the record and its borrows have ended. Worker writes are visible to the callback. |

Execution errors after acceptance use the callback path, including an error starting an accepted read. Continued progress assumes a live driver, eventual completion or cancellation of the underlying operation, and repeated polls with a positive delivery budget.

A record has one active submission across all ports. From acceptance until callback entry, the caller keeps its address, operation, callback, descriptors, buffers, and referenced resources valid and observes the operation’s access rules. For a read, the file stays open and the backend has exclusive write access to the destination. The callback may free the enclosing state or resubmit the record immediately. Dispatch saves everything it needs before invoking user code and makes no subsequent access through the retired submission. The recipient owns any resource carried by a successful result.

Driver-side submission and progress perform bounded, nonblocking backend steps. File I/O that might block the loop goes to an asynchronous kernel interface or provisioned workers. A runtime may coalesce multiple accepted operations into one kernel submission. Provisioned slots can hold execution bookkeeping and ready results without a heap allocation per request. Capacity includes staged, running, and ready-but-undelivered requests.

## Operations and results

Zig 0.17.0 defines seven tags in `Io.Operation`, namely `file_read_streaming`, `file_write_streaming`, `device_io_control`, `net_receive`, `net_send`, `net_read`, and `net_write`. Positional reads and deadline waits are available directly through `Io.File.readPositional` and `Io.Clock.Timestamp.wait`. This proposal adds operation descriptors for those two existing capabilities. `Operation.Result` already derives its alternatives from each operation’s `Result`. Backends implement the two tags through `Io.operate` and `Io.Batch` under their existing execution guarantees. Providing a completion port remains optional. A port can advertise its availability through `completionPort()` and reject an individual tag with `UnsupportedOperation`. Adding tags requires updates to existing exhaustive switches. [Zig 0.17.0 Operation](https://ziglang.org/documentation/0.17.0/std/#std.Io.Operation) · [Timestamp.wait](https://ziglang.org/documentation/0.17.0/std/#std.Io.Clock.Timestamp.wait)

| Tag | Inputs | Result |
| --- | --- | --- |
| `file_read_positional` | `Io.File`, destination vectors `[]const []u8`, and `u64` offset | One read with the short-read semantics of `Io.File.readPositional`. Zero indicates EOF or zero destination capacity. The tag carries the read-specific error union or a byte count. |
| `sleep_until` | An absolute `Io.Clock.Timestamp` on the `.awake` clock | `void` once the deadline is reached. A deadline already reached is immediately ready and follows the usual deferred delivery rule. |

The `.awake` clock is a precondition for these timer and driver deadlines. Relative-delay helpers sample that clock when the caller constructs the deadline. If a batch adds a timer due in 10 ms and first drives it 100 ms later, the timer is already due. Delaying a kernel submission or a batch await cannot restart the interval.

For the new read tag, factor the operation-specific errors into `Operation.FileReadPositional.Error`. Define `Io.File.ReadPositionalError` as that set combined with `Io.Cancelable` to preserve the 0.17 direct-style signature. Acknowledged cancellation is represented once, by the outer `error.Canceled` in `CompletionOutcome`. Successful or failed execution produces a result bearing the submitted tag. Typed adapters can flatten the two layers. A short read, an acquired resource, or another observable partial result must survive a concurrent stop request. Each additional supported tag needs a mapping that preserves its partial-result semantics. [Zig 0.17.0 positional read](https://ziglang.org/documentation/0.17.0/std/#std.Io.File.readPositional)

## Cancellation

`requestCancel` publishes a best-effort request and wakes the driver as needed. It returns without waiting for I/O or callback delivery. A queued worker may skip the operation. A worker already inside a blocking syscall may have to finish it. Acknowledged cancellation, success, and operation error are all possible terminal outcomes. A cancel request grants the caller no permission to release the buffer.

A `CancelKey` is copyable, valid only with its issuing port, and independent of caller-owned memory. Duplicate requests and requests for retired keys have no effect. The backend must make checking the submission identity and applying cancellation indivisible with respect to slot reuse. Implementations can serialize both on the driver, use a lock, or update a combined identity and state atomically. Checking a generation on one thread and later writing an unqualified stop bit allows that write to cancel the next occupant.

A port never reissues a key during its lifetime. A backend using finite generations retires a slot before its generation would repeat. If the last usable slot is exhausted permanently, admission closes and subsequent submissions receive `QueueClosed`; the owner can provision a fresh port. A stale key still requires a live issuing port. Stop registrations, wake handles, and the port itself each have their own lifetime.

## Progress and the sleep boundary

Only `poll` delivers callbacks. Dispatch is non-reentrant. A callback may submit and cancel, and can wake or enqueue application work. With budget zero, `poll` still performs a bounded backend step and delivers no callbacks. With a positive budget it delivers at most that many. A callback’s own running time is under application control. A driver must give previously ready entries an opportunity to run under repeated positive-budget polls, even when callbacks keep submitting more work.

On return, `delivered` counts callbacks from this invocation, `outstanding` counts accepted submissions still awaiting delivery including any newly submitted by callbacks, and `needs_poll` reports immediate driver work at that instant. A snapshot may become stale as soon as a worker completes or the host processes another input event.

**The sleep boundary is `prepareWait`.** This nonblocking, callback-free step advances staged submissions and arms or checks wake notification. It returns `run_again` if the driver has immediate work. It may return `may_sleep` only when each accepted operation can progress independently, will be advanced by an independently armed notification, or will be revisited at its deadline. The returned deadline is the earliest deadline that requires driver action. A staged request whose only possible completion depends on a future flush needs either an independently scheduled turn or an immediate retry. Partial kernel submission, a full submission ring, or exhaustion of an internal work budget must preserve one of these paths. Both an immediately ready callback and a due timer require another turn. Implementations are free to batch kernel entries across calls to `submit`. [liburing submission semantics](https://man7.org/linux/man-pages/man3/io_uring_submit.3.html)

Wake notification is sticky across the entire transition to sleep. `poll` acknowledges previously latched wake signals at entry; the owner checks its scheduler inbox **after** that point. A later wake is retained for the next turn. `prepareWait` and `wait` do not discard it. Several notifications may coalesce. The inbox supplies its own synchronized publication and consumption of the posted work.

### A dedicated driver

A producer enqueues a submission command into the application inbox, then calls `waker.wake()`. The driver follows this sequence (scheduler operations are illustrative):

```zig
while (scheduler.running()) {
    const turn = driver.poll(64);
    scheduler.runPostedCommands(64); // May call port.submit().
    if (turn.needs_poll or scheduler.hasRunnableWork()) continue;
    try driver.wait(scheduler.nextAwakeDeadline());
}
```

`wait` performs the equivalent of `prepareWait` internally, returns immediately on `run_again`, and otherwise waits until signaled or until the earlier of the application and queue deadlines. A spurious return is allowed. A producer signaling just before the actual wait has the same effect as one signaling during it. The example propagates a parking error to the owner, whose drain obligations are described below.

### An embedded GUI loop

For host embedding, the backend accepts a `HostWake` during driver initialization. Its `notify` is thread-safe, returns promptly, and posts a **deferred** driver turn on the host. It may be called on the driver thread during `submit` or on a worker thread. Its only job is to arrange a turn. The host keeps the hook and its context live through detachment. A backend that only supports a dedicated driver reports that limitation when host integration is requested.

```zig
// Host adapter pseudocode. Both a posted turn and the timer call onTurn.
fn onTurn(app: *App) void {
    _ = app.driver.poll(64);
    app.scheduler.runPostedCommands(64);
    if (app.scheduler.hasRunnableWork()) app.host.postTurn();
    switch (app.driver.prepareWait()) {
        .run_again => app.host.postTurn(),
        .may_sleep => |deadline| app.host.replaceIoTimer(deadline),
    }
}
```

`postTurn` may coalesce outstanding posts, but a post made during the current turn must arrange a subsequent turn. `replaceIoTimer(null)` disarms the queue’s host timer and leaves any posted turn intact. The backend signals on new immediate work, an earlier deadline that needs rearming, and a staged submission that needs the driver to start it. A runtime using a persistent native wake source can implement the same protocol. A backend fd and a next timeout are useful on platforms that support them. [libuv loop embedding](https://docs.libuv.org/en/v1.x/loop.html#c.uv_backend_fd) · [libuv cross-thread notification](https://docs.libuv.org/en/v1.x/async.html#c.uv_async_send)

Two timings determine whether the adapter works. If a click submits two reads after the last driver turn, the first staged read schedules a turn and both may be flushed together, even if the user never clicks again. If a worker finishes after `may_sleep(null)` but before the GUI blocks, its posted turn survives timer replacement and wakes the host. A GUI framework with a guaranteed before-sleep hook can perform the same handshake there.

## Positional read with borrowed storage

```zig
const ReadJob = struct {
    completion: Io.Completion = undefined,
    buffer: [4096]u8 = undefined,
    vectors: [1][]u8 = undefined,

    fn start(self: *ReadJob, port: Io.CompletionPort, file: Io.File) Io.SubmitError!Io.CancelKey {
        self.vectors = .{self.buffer[0..]};
        self.completion = .{
            .operation = .{ .file_read_positional = .{
                .file = file,
                .data = &self.vectors,
                .offset = 0,
            } },
            .callback = finished,
        };
        return port.submit(&self.completion);
    }

    fn finished(record: *Io.Completion, outcome: Io.CompletionOutcome) void {
        const self: *ReadJob = @fieldParentPtr("completion", record);
        const result = outcome catch |err| return reportReadError(err);
        const count = result.file_read_positional catch |err| return reportReadError(err);
        consumeBytes(self.buffer[0..count]);
    }
};
```

`start` receives the job at its final stable address. The outer slice borrows the array of destination descriptors; each descriptor also borrows its byte buffer. A local `var vectors = [_][]u8{self.buffer[0..]}` in `start` would leave `.data = &vectors` dangling on return. A temporary `&.{self.buffer[0..]}` has the same lifetime requirement. Keeping both fields in the job works even when the backend first inspects the descriptors on a later turn. `consumeBytes` consumes or copies its input within the job’s lifetime.

## Backpressure and partial startup

`QueueFull` is a synchronous rejection. Capacity becomes available immediately before delivery. With capacity one, a callback can resubmit its record. A callback that needs two slots may successfully start its first child and fail to start its second.

A scheduler can keep a bounded retry list in its own job records. After `poll` delivers callbacks it retries waiting jobs before sleeping, stopping on the next `QueueFull`. A rejected retry with live slots waits for another delivery. This works even when the slot was released by a different component. A callback must return to the driver before waiting for capacity. The port imposes no linked-list field on callers.

For a timed read, consider the order “submit read, then submit timer.” If the timer is rejected, the combinator records the admission error, requests cancellation of the accepted read, and keeps the parent, file, and buffer live. The read’s terminal callback accounts for any bytes or owned result, then the combinator can deliver the saved error. When both children are accepted, the winner requests cancellation of the loser and both must settle before the parent releases their borrows. A timeout therefore need not bound cleanup latency. Callers needing a direct-style timeout on one operation can also use `Io.operateTimeout`. [Zig 0.17.0 operation timeout](https://ziglang.org/documentation/0.17.0/std/#std.Io.operateTimeout)

## Adapting to futures and fibers

A **borrowing future** embeds its completion in caller-provided stable state. The callback stores a typed result and wakes a waiter. Publication and waiter registration are synchronized so either a waiter sees the result or the publisher sees the waiter. In a fiber runtime a scope can use the following adapter pattern:

```zig
var read: ReadFuture = undefined;
try read.start(port, file, buffer);
defer read.cancelAndJoin(scheduler);
const count = try read.await(scheduler);
consumeBytes(buffer[0..count]);
```

`cancelAndJoin` is idempotent after delivery. While work is outstanding it requests stop and parks the **fiber**, allowing the driver thread to keep dispatching. A GUI callback running directly on the only driver uses an asynchronous cleanup continuation. An **owning future** may release its consumer handle immediately if the producer retains the operation state and its buffer lease through delivery and disposes of an unclaimed result. A by-value handle returned from a helper must refer to stable storage established before submission.

A **fiber runtime** can store the leaf result in the parked task, mark it runnable, and resume it on the scheduler. If a task-level cancellation races with an already successful operation, the runtime preserves the operation’s result and applies its task-level cancellation policy at the next appropriate point. zio’s waiting path illustrates settling an interrupted operation before resuming its caller. [zio I/O waiting](https://github.com/lalinsky/zio/blob/main/src/common.zig) · [Zig 0.17.0 recancel](https://ziglang.org/documentation/0.17.0/std/#std.Io.recancel)

## Composing a high-level task

A caller interested in the final configuration should get one result after both reads, parsing, and file cleanup. The library can express that work directly:

```zig
fn loadConfig(io: Io, dir: Io.Dir, path: []const u8) !Config {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);

    var header: [8]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != header.len)
        return error.TruncatedConfig;

    var body: [32]u8 = undefined;
    if (try file.readPositionalAll(io, &body, header.len) != body.len)
        return error.TruncatedConfig;

    return parseConfig(&header, &body);
}
```

A caller can invoke this function directly or run it through `io.concurrent` to obtain a task future. A host that takes a callback for the whole function can schedule it on a runtime that owns a task frame and a completion hook. The runtime keeps the directory, path, and frame live, supplies the task’s `Io`, and can suspend at supported leaves. Each short read may start another leaf submission. The task frame retains local variables and `defer` across these suspensions. After return and cleanup, the hook invokes the host callback with the final value or error. `Config` must own or copy any bytes it retains from the local buffers. [Zig 0.17.0 Io.concurrent](https://ziglang.org/documentation/0.17.0/std/#std.Io.concurrent)

A caller with an already open file can express the read sequence as an explicit state machine. Its record holds the current offset, remaining buffer, phase, and final callback. Each callback advances by the actual count and resubmits on a short read, reports truncation at early EOF, or transitions from header to body. The final transition parses and delivers once. The author of the state machine owns this control flow; a leaf completion only describes one operation. [Boost.Asio composed operation example](https://www.boost.org/doc/libs/latest/doc/html/boost_asio/reference/async_compose.html)

## Shutdown and driver errors

The owner stops accepting application work, settles queued-but-unsubmitted jobs at the scheduler boundary, and calls `closeAdmission`. Closing is idempotent. All later submissions, including resubmissions from callbacks, return `QueueClosed`. Previously accepted requests retain their ordinary terminal delivery. The owner may request cancellation using retained keys and continues driving until `poll` returns with `outstanding == 0`. An outstanding blocking syscall can extend this drain.

An error from `wait` reports failure of the parking mechanism. The owner can close admission, switch to nonblocking polling (or an independent host wait), and drain. A backend offering a port must support progress and retirement through `poll` when its parking facility fails. If an execution facility fails, the backend stops admitting work that it cannot service, resolves in-flight accesses, and delivers each request’s actual result or a representable operation failure. For timers the driver can still compare the clock on successive polls. A failure to park or submit kernel work never authorizes early release of a borrowed buffer.

After the drain, the owner quiesces producers and joins outstanding stop registrations and wake calls. It then detaches the host hook, disarms the host timer, and removes or drains previously posted host turns before destroying the driver and its context. A foreign component can use the same lifetime discipline for its own requests while other components keep the shared port live.

## Alternatives and validation

A pull interface returning completed records in batches would let a host separate collection from dispatch and could reduce per-callback overhead. This proposal chooses callbacks as the initial public delivery boundary. A scheduler callback may simply mark a fiber runnable. A prototype should measure a pull variant on the same backend before committing to the extra public surface. Extending `Io.Batch` would share some machinery, but per-submission cancellation with terminal delivery and host wake integration would still require new contracts. A task for the entire function remains preferable when the consumer needs the function’s final result and cleanup. [Zig 0.17.0 Batch](https://ziglang.org/documentation/0.17.0/std/#std.Io.Batch) · [Zig 0.17.0 Future](https://ziglang.org/documentation/0.17.0/std/#std.Io.Future)

libxev provides a precedent for caller-owned completions and callback-time reuse. libuv separates worker execution, loop-thread delivery, and cancellation requests. These are useful independent implementation references for the ownership and threading rules above. [libxev completions](https://github.com/mitchellh/libxev/blob/main/docs/xev.7.scd) · [libuv worker-pool delivery](https://docs.libuv.org/en/v1.x/threadpool.html#c.uv_queue_work) · [libuv request cancellation](https://docs.libuv.org/en/v1.x/request.html#c.uv_cancel)

Prototype the read and timer on an evented backend and on a backend with provisioned workers. Also exercise an existing readiness-oriented tag such as `net_receive` to test whether the driver works for sockets without a new operation descriptor. Use the same public contract and deterministic interleavings on both backends.

| Scenario | Observable result |
| --- | --- |
| Two asset-file reads are queued from the audio engine and the second finishes first | The second request receives its own bytes and completion on its dispatch turn. The first remains valid through its own completion. |
| A GUI click stages two reads and no further input arrives | Both start and deliver. The backend may coalesce the kernel submissions. |
| A worker finishes between `may_sleep(null)` and host sleep; a producer signals just before a dedicated driver waits | The appropriate loop runs again in each case, without a periodic polling timer. |
| A timer becomes due before its first poll; callbacks use the entire budget | The timer is immediately ready. Pending deliveries get another turn. Zero budget executes no callbacks. |
| Old-key cancellation pauses across retirement and slot reuse; a reduced-width test key exhausts its generations | The new occupant is unaffected. No key is reissued. |
| A capacity-one callback frees or resubmits its record; another callback tries to start two children | Immediate reuse is safe. The rejected child produces no callback and the accepted child settles once. |
| The audio engine cancels a request before its key is published or while a worker is writing its buffer | The adapter settles the handoff and relinquishes every reference to the audio request before its cancel handler returns. |
| A borrowing future leaves scope on the only driver; a worker finishes after cancellation | The fiber or cleanup continuation yields progress and retains the buffer until delivery. |
| Parking fails during shutdown while a late wake or posted host turn still exists | Polling drains accepted requests. Teardown waits for outstanding access to the driver context. |

Compare asset streaming against a fixed worker pool that calls the engine directly, a task-per-read adapter, and a batch adapter with the same positional-read tag. Use identical reads, concurrency, and cancellation workloads. Account for request handoff and retirement in each measurement. Report bytes per outstanding request, allocations, kernel submissions per operation, throughput, and tail latency both for completion delivery and for one host turn. These measurements determine the cost of the delivery model and the batching opportunity under a real host loop.
