# Explicit execution contexts and completion tokens for std.Io

Status: exploratory draft requiring revision. The generic IoWith(Token) design below conflicts with the goal of preserving concrete I/O interfaces and can propagate type specialization into functions and containing structs. A default token preserves the default call path but does not resolve that conflict. [The concrete completion interface review](io-concrete-completion-interface-review.md) records the narrower candidate now recommended for evaluation. This file preserves the earlier design for comparison, not as the current recommendation.

API names and code examples below are proposed interfaces, not APIs available in current Zig. The examples illustrate contracts rather than provide an implementation of a runtime or sender library.

## Summary

Separate two independent choices in the I/O interface:

- An owning Context determines how operations execute: backend, scheduling, worker threads, fiber support, and progress.
- A completion token carried by a borrowed Io handle determines what an operation returns and how its completion reaches the caller.

Retain direct result delivery as the default. Allow the same operation to produce a future, construct a lazy sender, or deliver a callback without first converting through an independently awaited task future.

Context initialization constructs resources. Entering and driving an execution context is a separate, explicit action. In particular, initializing a fiber context does not implicitly enroll the caller as its main fiber.

These are separable extensions: explicit context driving and alternative completion policies should be evaluated independently, even though they compose in the proposed API.

## Motivation

The current Io handle already makes backend selection explicit through userdata and a vtable. Direct-style operations return their result to the caller. Backend implementations may block an OS thread or suspend and resume the current fiber. Explicit calls to async and concurrent create task futures. Current std.Io is therefore not a future-per-operation API.

That model is natural for sequential task bodies. It is less direct when the consumer is a receiver graph, a callback-driven application, or a foreign event loop. Adapting a standalone task future to those consumers requires a place to await it and a protocol for cancellation and reclamation.

The execution boundary can also be implicit. In the examined Zig 0.17.1 Linux Uring implementation, init records the calling execution flow as main_fiber; concurrent creates child fibers and await yields the current fiber. This proposal makes participation in that scheduling domain explicit through context driving.

The goal is to preserve ordinary sequential I/O while making other delivery models and execution entry points available as explicit choices.

## Concepts and ownership

| Concept | Responsibility | Ownership |
| --- | --- | --- |
| Context | Own execution resources, accept work, drive progress, drain shutdown | Owning, stable address after use |
| Scheduler | Arrange runnable work, including ready-task selection, resumption, and execution affinity | Configured or owned by Context |
| Io | Refer to an execution context and carry a completion policy | Borrowed, cheap to copy |
| Operation | Describe one operation and its completion state | Owned according to the selected token |
| Token | Adapt initiation and completion to a consumer | Stored by value in an Io view |

Context and scheduler are responsibilities, not a requirement to allocate separate objects. A concrete backend may implement both in one object. Two Io values can share one context; two contexts can use a shared thread pool if the backend supports that arrangement.

Context owns the lifetime of the execution domain. Its run method drives backend completions and lets its scheduler select and resume runnable work. Scheduler names this scheduling mechanism; it is not another owning runtime or a completion policy. A CompletionScheduler exposed to a callback is a borrowed delivery target, possibly belonging to a host loop, and does not grant ownership of that loop or permission to drive or destroy it.

Io does not transfer context ownership when copied or passed to a function. Selecting a different completion scheduler transfers continuation delivery, not ownership of the file, runtime, or underlying kernel request.

## Io representation

Preserve the existing backend-handle pattern and specialize only the policy:

~~~zig
pub const Io = IoWith(Direct);

pub fn IoWith(comptime Token: type) type {
    return struct {
        userdata: ?*anyopaque,
        vtable: *const VTable,
        token: Token,

        pub fn withToken(self: @This(), token: anytype) IoWith(@TypeOf(token)) {
            return .{
                .userdata = self.userdata,
                .vtable = self.vtable,
                .token = token,
            };
        }
    };
}
~~~

userdata identifies a concrete context instance. vtable selects the implementation for that kind of context. token selects the completion adapter. The vtable is shared between token specializations; a backend does not implement a separate vtable for every token.

For example, two fiber loops have different userdata pointers and may share one vtable. Direct and UseSender views of the same loop share both pointers.

Existing code can continue to name the concrete default type std.Io. A runtime's existing io() factory returns that default view. Default construction belongs to this factory; tokens requiring an allocator, handler, or context must receive those values explicitly. No default function parameters or function overloading are assumed.

## Explicit execution contexts

For an evented fiber context, the proposed lifecycle is:

| Action | Contract |
| --- | --- |
| init | Initialize resources without starting user task bodies, launching workers, or adopting the caller as a fiber |
| spawn | Register a root task; do not execute its body inline |
| run | Explicitly enter the context on the calling thread and drive registered work |
| requestStop | Close admission and request cooperative cancellation of accepted work |
| deinit | Release a quiescent context; do not implicitly run pending user code |

run ends after accepted work and required completion deliveries have drained. On an unhandled root-task error it requests cancellation of peers, drains them, and returns the error. Root tasks return an error union with a void payload, with their error set widened at the registration boundary; cancellation requested as part of normal context shutdown is not an unhandled application error.

spawn may register more work while run is active and admission is open. requestStop rejects subsequent submissions with ContextClosed. A first version permits one driver thread per evented context and treats shutdown as terminal; restarting a context is not part of the initial scope. Driving an already terminal, quiescent context is a no-op so error-path draining is idempotent. Concurrent or recursive run calls on the same evented context are not permitted.

A thread-pool context may expose an explicit start action for its workers instead of a caller-driven event loop. A host-loop adapter may provide a bounded poll action. The invariant is that execution entry is explicit and appropriate to the backend, rather than every context requiring an identical run loop implementation.

Direct waiting in a fiber context requires execution inside that context. It does not silently attach a foreign thread. Future.await follows the same waiting-entry rules. An explicit blockOn helper may enter a context for one root computation. A blocking context can support direct calls on ordinary threads without creating fibers.

The context must outlive its tasks, requests, future consumers, and callback deliveries. Shutdown must not synchronously join its own executing task. Callers request stop from within the context, then drain and destroy it at the owning boundary.

## Completion policies

For an operation whose result type is ReadError!usize:

| Token | Initiation | Return to the initiating caller | Completion |
| --- | --- | --- | --- |
| Direct | Start now and wait | ReadError!usize | Resume the current flow or finish a blocking call |
| UseFuture | Start now | InitiateError!Future(ReadError!usize) | Store the result for one consumer |
| UseSender | Construct an operation description | A sender value | Submit at start and notify its connected receiver |
| Callback | Start now | InitiateError!void | Invoke or post the supplied handler |

Direct specifies a result-delivery model, not a scheduler. It can be implemented through fiber suspension or thread blocking. UseFiber is therefore not a completion policy.

UseFuture requires explicit allocation policy where state allocation is necessary. A future must be consumed or canceled and joined before its owned state and borrowed buffers can be released. Callback initiation must provide ownership for its registration state, for example through an explicit allocator or caller-owned storage. UseSender can put operation state in receiver-owned connection storage; this does not imply that every backend can avoid all allocations.

The standard library need not define a sender/receiver framework. UseSender can be supplied by a third-party library implementing the token protocol.

Callbacks run on a specified completion scheduler, defaulting to the initiating context. Choosing a host scheduler does not change where the I/O executes. A context remains responsible for an accepted delivery until the target scheduler has taken ownership; shutdown must either complete that handoff or report an explicit delivery failure. Detached, silently dropped resource-owning results are not permitted.

## Operation initiation protocol

A token receives an inert, typed operation description. It determines its return type and constructs completion state at a stable address before starting the operation. Conceptually:

~~~zig
pub fn readPositional(
    file: File,
    io: anytype,
    buffers: []const []u8,
    offset: u64,
) @TypeOf(io.token).Return(ReadOperation) {
    return io.token.initiate(ReadOperation{
        .runtime = .{ .userdata = io.userdata, .vtable = io.vtable },
        .file = file,
        .buffers = buffers,
        .offset = offset,
    });
}
~~~

ReadOperation exposes a Result type and an initiation method. A sleep operation follows the same protocol with Cancelable!void as its result. Token initiation is generic code; the backend entry points remain concrete, type-erased operations.

The adapters can have the following shape. Sender and Future below stand for implementations of their respective completion-state protocols, not additional tasks that await opaque task futures:

~~~zig
// Supplied by a sender library.
pub const UseSender = struct {
    pub fn Return(comptime Operation: type) type {
        return Sender(Operation);
    }

    pub fn initiate(_: UseSender, operation: anytype) Return(@TypeOf(operation)) {
        return .{ .operation = operation }; // Store only; submit at start().
    }
};

// Supplied by the standard completion adapters.
pub const UseFuture = struct {
    allocator: std.mem.Allocator,

    pub fn Return(comptime Operation: type) type {
        return InitiateError!Future(Operation.Result);
    }

    pub fn initiate(self: UseFuture, operation: anytype) Return(@TypeOf(operation)) {
        return Future(@TypeOf(operation).Result).start(self.allocator, operation);
    }
};
~~~

InitiateError includes allocation failure and rejection by a closed context. An immediate operation failure after acceptance, such as a failed read, is delivered through the selected completion channel rather than also being returned as an initiation error.

The minimum backend protocol is submission, a separate cancellation request, and exactly one final completion notification. A conceptual read entry accepts a stable read request containing arguments and a typed completion interface. An implementation must also define where backend-specific state lives. An initial implementation may allocate backend-owned entries; an allocation-free storage protocol is a separate optimization, not an assumed consequence of token dispatch.

The raw backend may finish inline. Token adapters must protect initialization and submission until the submission call has returned. A rejected submission produces an initiation error and no later completion. Once accepted, the request produces exactly one final result, including submission-to-kernel failures.

Direct and future policies can use the context's wait/resume machinery. Callback and sender policies can dispatch completion directly without first manufacturing a task future or a task whose only role is to await it.

## Completion and reclamation

The completion boundary must support receiver-driven storage reuse:

1. All kernel and worker access to borrowed operation arguments has ended.
2. Cancellation registrations that could access caller-owned state are detached or synchronized.
3. Any backend state needed after delivery has independent ownership.
4. The adapter delivers the result. The consumer may immediately destroy or reconstruct its operation storage.
5. Neither the backend nor the adapter accesses that caller-owned storage afterward.

Completion may transfer a file or socket, not just a scalar. If delivery is abandoned after such an operation succeeds, an identified owner must dispose of the resource. Read and write completion must also preserve the documented semantics of partial progress.

Placing a std.Io.Group inside sender storage does not satisfy this contract if its task delivers to the receiver before returning: the runtime may still touch the Group after receiver completion. Runtime task lifetime and caller operation lifetime must have separate, explicit ownership when they overlap.

Future state likewise needs producer and consumer lifetime protection. Notifying a waiter is not sufficient permission to free memory that a completing producer still uses. The exact synchronization mechanism is an implementation choice; single delivery and safe retirement are mandatory.

## Cancellation

Expose operation-level requestCancel separately from waiting for completion. The request must not wait for I/O termination or forcibly destroy an executing task. It can be issued before execution starts and must be remembered through publication. A pre-canceled operation must not accidentally start work after its consumer has been told it stopped.

Direct waiting connects cancellation of the current task to the pending operation, then resumes with its actual result. A sender's stop callback requests cancellation; final completion determines whether its receiver gets a value, error, or stopped notification. A future's cancel(io) may retain the familiar request-and-wait behavior, while a separate requestCancel operation supports nonblocking signaling.

Cancellation is advisory and races with success. A successfully acquired resource or completed transfer cannot simply be replaced with a stopped result without disposing of that resource or preserving the operation's progress contract. There is no fixed cancellation latency guarantee and no forced interruption of arbitrary CPU code.

Task cancellation and operation cancellation remain distinct. Canceling a task propagates to what it is waiting for. Canceling a standalone read need not cancel its entire execution context.

## Tasks and operation futures

Task APIs retain their meaning. io.concurrent(function, args) schedules an arbitrary function and returns a future for that function's result. Its argument list explicitly determines which Io view reaches the function; a token is not injected into arbitrary function arguments.

A read using UseFuture returns a future for one operation. Its implementation need not spawn a separate function task merely to wait for that operation. Task and operation futures may share the same public consumption interface without sharing an identical internal representation.

This remains ordinary direct-style code inside a scheduled task:

~~~zig
fn readChunk(io: std.Io, file: File, buffers: []const []u8) !usize {
    return try file.readPositional(io, buffers, 0);
}

// Inside a running context:
var task = try io.concurrent(readChunk, .{ io, file, buffers });
const count = try task.await(io);
~~~

Switching a single operation to UseSender does not turn an arbitrary function containing try, loops, and defer into a sender. Such functions continue to use Direct, or explicitly construct token-aware compositions.

## Examples

[The companion examples](io-context-completion-examples.zig) show:

- The same file read delivered through Direct, UseFuture, UseSender, and Callback.
- Two fiber tasks registered before an explicit run.
- A UI context driven on the main thread and a backend context driven on another thread.

Two Io values do not imply two threads. Two contexts are useful for independent affinity and lifecycle boundaries; a single multithreaded fiber context can also run multiple tasks in parallel. A GUI already owning its event loop should use an adapter driven by that host, rather than enter a second competing loop on the UI thread.

## Ecosystem use cases

[Zio](https://github.com/lalinsky/zio#architecture) already separates its callback-based event loop, coroutine primitives, and full runtime, and already implements std.Io. The proposed benefit is letting its completion layer serve additional consumers through common operation interfaces; existing direct-style compatibility is not missing today.

[Libxev](https://github.com/mitchellh/libxev#integration-with-zig-016-stdio) documents that its existing assumptions do not fit std.Io well and that integration requires substantial API changes. A completion-based backend boundary could address the delivery-model portion of that mismatch. It would not automatically provide missing operations or preserve libxev's entire API.

[Blazio](https://github.com/lalinsky/blazio) uses zio.ev to provide a CPython asyncio event loop and asynchronous files. It illustrates a consumer that already has its own event loop and future model. A completion adapter could deliver results to that host without requiring a Zig task whose only role is to await an intermediate future. Python threading and object-lifetime requirements still belong to the host adapter.

These are architectural opportunities inferred from the projects' interfaces, not endorsements by their maintainers or measured speedups.

## Compatibility and scope

The default std.Io remains a concrete direct-style type. Existing operation call syntax and functions explicitly accepting std.Io can remain source-compatible on this path. Operation implementations accepting alternative policies must become generic or expose a generic companion entry point.

This is not backend ABI compatibility. Vtables, completion storage, and cancellation plumbing require changes. Buffered Reader/Writer interfaces and arbitrary higher-level algorithms do not automatically become token-polymorphic. Side-effect-free queries, such as querying a timestamp, need not be tokenized merely because they take an Io.

Explicit context entry is a separate behavioral change. Existing evented code relying on initialization adopting its caller must migrate to spawn/run or an explicit blockOn boundary. Preserving a default token does not eliminate this migration. Existing Threaded-style entry points can remain available during a staged transition.

Initial scope should cover positional file reads and sleep, Direct and UseFuture, a callback adapter, and one external sender adapter. Extend the operation set after testing resource-returning operations and partial-progress semantics. No language changes, implicit async transformation, mandatory sender library, or mandatory fiber implementation are required by this proposal.

## Alternatives and tradeoffs

Adding onComplete to Future would also support push delivery, but requires a runtime-level completion and ownership protocol for the opaque future. Tokens instead allow consumers that do not need a future to select their representation at initiation. This advantage must be weighed against added API surface and generic instantiations.

A separate completion submission interface with unchanged std.Io is another viable design. It would preserve the existing concrete handle while exposing adapters explicitly. The case for carrying a token in Io is consistency across operation calls and easy policy rebinding; the case against it is policy propagation through existing structs and generic code.

An operation-level token parameter is simpler to localize but repeats policy at each call. An Io view makes policy selection reusable while still permitting a caller to rebind it for one operation.

Callback-capable backends still need scheduling, synchronization, cancellation, and resource retirement. This proposal does not promise zero allocation, fewer threads on every platform, or universal performance improvements.

## Validation and adoption

A prototype should compare the current direct-style path, a task-future bridge, and native completion adapters on the same backend. Measure allocations, live state size, task count, scheduling transitions, throughput, and tail latency. Include thread-pool and fiber backends, immediate and delayed completion, and constrained concurrency.

Required correctness cases include pre-cancellation, cancellation during submission, cancellation racing success, failed submission, immediate completion, completion destroying sender storage, future producer/consumer retirement, and successful resource acquisition after cancellation. Exercise cross-context delivery and shutdown while callbacks remain queued.

Suggested adoption proceeds in two independently reviewable parts: first establish operation completion and cancellation contracts plus token adapters; then add explicit evented-context entry and migrate runtime bootstrap. Preserve default direct-style call sites throughout, while documenting runtime and backend migration separately.

## Prior art

[Asio completion tokens](https://www.boost.org/doc/libs/latest/doc/html/boost_asio/overview/model/completion_tokens.html) demonstrate one operation supporting callbacks, futures, and coroutine-oriented interfaces through completion adaptation. Binding a token to an Io view applies that separation to Zig's explicit I/O handle.

The current standard-library baseline examined for this proposal is Zig 0.17.1. In that source, Io contains userdata and vtable; File.readPositional directly returns an error union; Io.concurrent produces a task future; and the Linux Uring initializer registers main_fiber. Those existing behaviors are the starting point, not claims that all current I/O creates futures or that every backend uses fibers.
