# Concrete completion interface for std.Io

Status: design review and revised candidate. Names below are proposed APIs, not currently available interfaces. The generic IoWith(Token) draft is retained separately for comparison.

## Decision

Preserve std.Io as a concrete userdata plus vtable interface. Keep existing direct-style operation signatures and result types. Explore a separate, concrete completion-submission capability for leaf operations, with optional generic consumer adapters confined to that boundary.

Do not make arbitrary library functions, Reader/Writer structs, or callback tables generic over a completion token. Explicit context entry is an independent lifecycle proposal, not a prerequisite for the completion capability.

## Motivation and existing mechanisms

Zig's I/O design emphasizes reusable code across execution models. Its non-generic interface also avoids specialization by backend. [The design discussion](https://kristoff.it/blog/zig-new-async-io/#design-goals) explicitly describes code reuse and code-bloat tradeoffs. [Zig 0.15.1 release notes](https://ziglang.org/download/0.15.1/release-notes.html#Motivation) describe how generic reader/writer interfaces propagated into containing structs and functions, motivating concrete replacements.

A default token does not preserve these properties for consumers of alternative tokens. A generic function can still have precise error types, but it does not supply one uniform runtime function-pointer signature whose result changes between a value and a sender. Typed wrappers do not automatically transform try, loops, or defer into asynchronous composition.

The standard library already has Io.Operation, Io.Operation.Storage, and Io.Batch. Storage is supplied by the caller, and Batch manages submission and completion records. [Zig 0.16.0 release notes](https://ziglang.org/download/0.16.0/release-notes.html#Batch) identify this as the operation-level concurrency interface and a way to reduce task overhead. The proposed addition should explain what it adds to Batch: explicit submission/progress integration, completion delivery, and targeted cancellation. It should reuse or extend existing descriptors rather than introduce an unrelated duplicate operation hierarchy.

## Minimum interface candidate

Start with one completion per submit call to keep acceptance semantics unambiguous:

~~~zig
// Inside the existing concrete Io interface:
pub fn submitCompletion(io: Io, completion: *Completion) SubmitError!void;
pub fn requestCancelCompletion(io: Io, completion: *Completion) void;
~~~

A rejected submission returns an error, retains no reference, and never delivers a callback. A successful submission accepts ownership of execution, not ownership of the caller's storage, and eventually delivers exactly one terminal completion. Kernel submission errors occurring after acceptance belong to that terminal result.

The existing vtable cancel entry consumes a task future and waits for it; it must not be repurposed for an operation pointer. The completion cancellation entry is separate and requests cancellation without joining the operation.

Expose support as a capability or a default unsupported extension so existing third-party implementations are not assumed to gain it automatically. A blocking backend may use an explicitly provisioned worker pool, but submit must not silently execute a blocking operation on the initiating event-loop thread. Saturation and unsupported operations need explicit failure semantics.

## Completion storage

Caller-owned intrusive records make a path without per-operation heap allocation possible. They do not establish that every backend can use that path for every operation.

A fixed inline reservation is a possible ABI choice, but its size and alignment must be derived from supported backend states. Eight usize values are 64 bytes on a 64-bit target and 32 bytes on a 32-bit target. Requirements can include kernel structures, queue links, state arbitration, vectored-I/O conversion buffers, and cancellation bookkeeping. A compile-time assertion rejects states that do not fit; it does not prove the reservation accommodates all present or future implementations.

Evaluate the existing Operation.Storage layout first. Other choices include operation-specific storage, caller-provided size/alignment-checked storage, and explicit allocation for backends requiring more space. The proposal must state which extensions a fixed reservation excludes and must not claim universal zero allocation before measuring actual implementations and fallback routes.

Use platform-neutral buffer descriptors at the public boundary where possible, such as slices of byte slices. Making POSIX iovec part of a universal operation descriptor introduces conversion and portability requirements on other targets.

## Cancellation and reuse contract

Cancellation requests race with completion. A request does not itself make storage reusable or guarantee an error.Canceled result. The final completion remains the authority on success, failure, cancellation, and acquired resources.

An accepted record, its buffer descriptors, and borrowed buffers remain stable and alive until the defined completion boundary. Before invoking the terminal callback, the backend must retire all kernel and worker references to caller-owned storage, including outstanding cancellation bookkeeping. If the callback may destroy or reinitialize that record, no callback epilogue may access its scratch area afterward.

Late cancellation requests require synchronized lifetime protection. A generation counter can help reject stale requests but does not by itself make a freed pointer safe. Callers must detach stop registrations before releasing the operation, or the backend must provide an explicit safe cancellation-handle lifetime protocol.

The interface must specify whether callbacks can run inline, their execution thread, reentrancy rules, and whether completion can precede submit returning on another thread. An acceptance convention and startup-lifetime guard must cover these possibilities. Resource-owning results that cannot be delivered must have an identified disposal owner.

## Batching and progress

If a later batch-submit API returns an error after accepting a prefix, the caller must know exactly which records were accepted. Choose all-or-nothing acceptance, an explicit accepted-prefix report, or per-item acceptance status. An undifferentiated error return is insufficient for partial acceptance.

Define progress separately from waiting. A host loop needs to drive completions or integrate a supported polling/notification mechanism without scheduling a task whose only purpose is to await a Batch. Thread affinity and context shutdown must account for pending callbacks and accepted handoffs to other loops.

## Adapters and proposal scope

A sender adapter can embed a concrete Completion in its operation state and submit it at start. Its stop callback requests operation cancellation, and the terminal callback completes the receiver. A future adapter can own a Completion plus result state and producer/consumer lifetime protection. A callback consumer can submit directly.

These adapters may be generic locally. They do not require changing a library function accepting std.Io into a function accepting Io(Token), and they do not turn a high-level direct-style function into a sender automatically.

Initial evaluation should implement read and sleep on an evented backend and a preconfigured blocking worker pool. Test acceptance failure, inline/reentrant completion if allowed, cancellation during submission, stale cancellation, immediate record reuse, and resource-returning operations. Measure storage, allocations, scheduling, and comparison with existing Batch before expanding the interface.
