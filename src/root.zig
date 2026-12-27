//! Zig-native sender/receiver execution, inspired by P2300 and NVIDIA stdexec.
const core = @import("execution/protocol.zig");
const wait = @import("consumers/sync_wait.zig");
const fluent = @import("execution/sender.zig");
const transform = @import("algorithms/transform.zig");
const let_algo = @import("algorithms/let.zig");
const cb = @import("callbacks/init.zig");
const adaptors = @import("algorithms/adaptors.zig");
const policy = @import("algorithms/bulk_policy.zig");
const types = @import("types.zig");

pub const meta = @import("meta.zig");
pub const Values = meta.Values;
pub const Timing = meta.Timing;
pub const Affinity = meta.Affinity;
pub const Topology = meta.Topology;
pub const CompletionBehaviour = meta.CompletionBehaviour;
pub const getCompletionBehaviour = meta.getCompletionBehaviour;
pub const Sender = types.Sender;
pub const Immediate = types.Immediate;
pub const Just = types.Just;
pub const JustError = types.JustError;
pub const JustStopped = types.JustStopped;
pub const ReadEnv = types.ReadEnv;
pub const ReadAllocator = types.ReadAllocator;
pub const UnlessStopRequested = types.UnlessStopRequested;
pub const VariantSender = types.VariantSender;
pub const Then = types.Then;
pub const UponError = types.UponError;
pub const UponStopped = types.UponStopped;
pub const AsyncScopeToken = @import("scopes/async_scope.zig").Token;
pub const LetAsyncScope = types.LetAsyncScope;
pub const LetValue = types.LetValue;
pub const LetError = types.LetError;
pub const LetStopped = types.LetStopped;
pub const WhenAll = types.WhenAll;
pub const SequenceLast = types.SequenceLast;
pub const sequenceLast = @import("algorithms/sequence.zig").sequenceLast;
pub const Sequence = types.Sequence;
pub const sequence = @import("algorithms/sequence.zig").sequence;
pub const WhenAny = types.WhenAny;
pub const Bulk = types.Bulk;
pub const Repeat = types.Repeat;
pub const RepeatUntil = types.RepeatUntil;
pub const WithStopToken = types.WithStopToken;
pub const Retire = types.Retire;
pub const FinishWith = types.FinishWith;
pub const Schedule = types.Schedule;
pub const StartsOn = types.StartsOn;
pub const ContinuesOn = types.ContinuesOn;
pub const WriteEnv = types.WriteEnv;
pub const Unstoppable = types.Unstoppable;
pub const On = types.On;
pub const OnWith = types.OnWith;
pub const getCompletionScheduler = @import("detail/scheduled.zig").getCompletionScheduler;
pub const Affine = types.Affine;
pub const ScheduleFrom = types.ScheduleFrom;
pub const StoppedAsOptional = types.StoppedAsOptional;
pub const StoppedAsError = types.StoppedAsError;
pub const IntoVariant = types.IntoVariant;
pub const WhenAllWithVariant = types.WhenAllWithVariant;

pub const BulkChunked = types.BulkChunked;
pub const BulkUnchunked = types.BulkUnchunked;
pub const Shared = types.Shared;
pub const Associated = types.Associated;
pub const SpawnFuture = types.SpawnFuture;

pub const asSender = fluent.asSender;

pub const Env = core.Env;
pub const EnvOf = core.EnvOf;
pub const UnstoppableEnv = core.UnstoppableEnv;
pub const NeverStopToken = core.NeverStopToken;
pub const StopSource = core.StopSource;
pub const StopToken = core.StopToken;
pub const StopCallback = core.StopCallback;
pub const StopCallbackFor = core.StopCallbackFor;
pub const Completion = core.Completion;
pub const Connection = @import("execution/connect.zig").Connection;
pub const SimpleCountingScope = @import("scopes/simple_counting_scope.zig");
pub const CountingScope = @import("scopes/counting_scope.zig");
pub const spawn = @import("consumers/spawn.zig").spawn;
pub const spawnFuture = @import("consumers/spawn_future.zig").spawnFuture;
pub const StartScheduler = @import("schedulers/start_scheduler.zig");
pub const ScheduleTask = @import("detail/task.zig").Task;
pub const connectInto = core.connectInto;
pub const ValueRef = core.ValueRef;
pub const TypedReceiver = core.TypedReceiver;
pub const start = core.start;
pub const DeinitStorage = core.DeinitStorage;
pub const DeinitKind = core.DeinitKind;
pub const CleanupContinuation = core.CleanupContinuation;
pub const cleanupOperation = core.cleanupOperation;
pub const cleanupOperations = core.cleanupOperations;
pub const CleanupSequence = @import("execution/cleanup.zig").CleanupSequence;
pub const cleanupSequence = @import("execution/cleanup.zig").cleanupSequence;
pub const moveValue = core.moveValue;
pub const discardSender = core.discardSender;

pub fn just(values: anytype) Just(@typeInfo(@import("detail/tuple.zig").ValueTuple(@TypeOf(values))).@"struct".field_types) {
    return asSender(@import("senders/immediate.zig").just(values));
}
/// Create a sender by transferring the value or tuple out of mutable storage.
pub fn justMove(source: anytype) @TypeOf(just(source.*)) {
    return just(moveValue(source));
}
pub fn justError(comptime ValueTuple: type, err: anyerror) JustError(@typeInfo(ValueTuple).@"struct".field_types) {
    return asSender(@import("senders/immediate.zig").justError(ValueTuple, err));
}
pub fn justStopped(comptime ValueTuple: type) JustStopped(@typeInfo(ValueTuple).@"struct".field_types) {
    return asSender(@import("senders/immediate.zig").justStopped(ValueTuple));
}
pub fn readAllocator() ReadAllocator {
    return asSender(@import("senders/read_allocator.zig").ReadAllocator{});
}
pub fn readEnv() ReadEnv {
    return asSender(@import("senders/read_env.zig").readEnv());
}
/// Check the receiver's stop token once, when started.
pub fn unlessStopRequested() UnlessStopRequested {
    return just(.{}).unlessStopRequested();
}
/// Connect just the active member of a tagged union of senders.
pub fn variantSender(choice: anytype) VariantSender(@TypeOf(choice)) {
    return .{ .inner = .{ .choice = choice } };
}
pub fn withStopToken(input: anytype, token: StopToken) WithStopToken(@TypeOf(input)) {
    return asSender(@import("algorithms/with_stop_token.zig").withStopToken(input, token));
}
/// Run child cleanup and release inner scope records before completing the
/// outer receiver. Rejects borrowed results at compile time.
pub fn retire(input: anytype) Retire(@TypeOf(input)) {
    return asSender(@import("algorithms/retire.zig").retire(input));
}
pub fn then(input: anytype, comptime callback: anytype, args: anytype) Then(@TypeOf(input), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return asSender(transform.then(input, cb.init(callback, args)));
}
pub fn uponError(input: anytype, comptime callback: anytype, args: anytype) UponError(@TypeOf(input), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return asSender(transform.uponError(input, cb.init(callback, args)));
}
pub fn uponStopped(input: anytype, comptime callback: anytype, args: anytype) UponStopped(@TypeOf(input), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return asSender(transform.uponStopped(input, cb.init(callback, args)));
}
/// After success, invoke a factory type or function with its captured arguments
/// followed by the input completion values. An existing sender ignores the
/// input values. Errors and stops bypass the target.
pub fn letValue(
    input: anytype,
    target: anytype,
    args: anytype,
) LetValue(@TypeOf(input), @TypeOf(@import("algorithms/let_value.zig").capture(target, args)), .{}) {
    return asSender(@import("algorithms/let_value.zig").letValue(input, target, args));
}
/// Bind a scope token followed by the upstream values, and await all children.
pub fn letAsyncScope(input: anytype, target: anytype, args: anytype) LetAsyncScope(@TypeOf(input), @TypeOf(@import("algorithms/let_value.zig").captureFor("letAsyncScope", target, args)), .{}) {
    return .{ .inner = .{ .sender = input, .callback = @import("algorithms/let_value.zig").captureFor("letAsyncScope", target, args) } };
}
pub fn letError(input: anytype, target: anytype, args: anytype) LetError(@TypeOf(input), @TypeOf(@import("algorithms/let_value.zig").captureFor("letError", target, args)), .{}) {
    return asSender(let_algo.letError(input, @import("algorithms/let_value.zig").captureFor("letError", target, args)));
}
pub fn letStopped(input: anytype, target: anytype, args: anytype) LetStopped(@TypeOf(input), @TypeOf(@import("algorithms/let_value.zig").captureFor("letStopped", target, args)), .{}) {
    return asSender(let_algo.letStopped(input, @import("algorithms/let_value.zig").captureFor("letStopped", target, args)));
}
/// Join at least two senders and concatenate their success tuples in input order.
pub fn whenAll(senders_tuple: anytype) WhenAll(@typeInfo(@TypeOf(senders_tuple)).@"struct".field_types) {
    const Tuple = Values(@typeInfo(@TypeOf(senders_tuple)).@"struct".field_types);
    return asSender(@import("algorithms/when_all.zig").whenAll(@as(Tuple, senders_tuple)));
}
pub fn whenAny(senders: anytype) WhenAny(@TypeOf(senders)) {
    return asSender(@import("algorithms/when_any.zig").whenAny(senders));
}
pub fn bulk(input: anytype, count: usize, comptime callback: anytype, args: anytype) Bulk(@TypeOf(input), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return asSender(@import("algorithms/bulk.zig").bulk(input, count, cb.init(callback, args)));
}
pub fn repeat(input: anytype) Repeat(@TypeOf(input)) {
    return asSender(@import("algorithms/repeat.zig").Repeat(@TypeOf(input), false){ .sender = input });
}
pub fn repeatUntil(input: anytype) RepeatUntil(@TypeOf(input)) {
    return asSender(@import("algorithms/repeat.zig").Repeat(@TypeOf(input), true){ .sender = input });
}
pub fn schedule(scheduler: anytype) Schedule(@TypeOf(scheduler)) {
    return asSender(scheduler.schedule());
}
pub fn startsOn(scheduler: anytype, input: anytype) StartsOn(@TypeOf(scheduler), @TypeOf(input)) {
    return asSender(@import("algorithms/starts_on.zig").startsOn(scheduler, input));
}
pub fn continuesOn(input: anytype, scheduler: anytype) ContinuesOn(@TypeOf(input), @TypeOf(scheduler)) {
    return asSender(@import("algorithms/continues_on.zig").continuesOn(input, scheduler));
}
/// Keep the output result after stopping and retiring the input. A successful
/// input can close its queue while the output continues to drain.
pub fn finishWith(input: anytype, output: anytype) FinishWith(@TypeOf(input), @TypeOf(output)) {
    return asSender(@import("algorithms/finish_with.zig").FinishWith(@TypeOf(input), @TypeOf(output)){
        .input = input,
        .output = output,
    });
}
pub const writeEnv = adaptors.writeEnv;
pub const unstoppable = adaptors.unstoppable;
pub const on = adaptors.on;
pub const onWith = adaptors.onWith;
pub const affine = adaptors.affine;
pub const scheduleFrom = adaptors.scheduleFrom;
pub const stoppedAsOptional = adaptors.stoppedAsOptional;
pub const stoppedAsError = adaptors.stoppedAsError;
pub const intoVariant = adaptors.intoVariant;
pub const whenAllWithVariant = adaptors.whenAllWithVariant;
pub const syncWaitWithVariant = adaptors.syncWaitWithVariant;
pub const parallel = policy.parallel;
pub const sequenced = policy.sequenced;
pub const bulkChunked = policy.bulkChunked;
pub const bulkUnchunked = policy.bulkUnchunked;
pub const associate = @import("algorithms/associate.zig").associate;
pub const split = @import("algorithms/split.zig").split;
pub const splitWithScheduler = @import("algorithms/split.zig").splitWithScheduler;

pub const InlineScheduler = @import("schedulers/inline.zig").InlineScheduler;
pub const TrampolineScheduler = @import("schedulers/trampoline.zig").TrampolineScheduler;
pub const ThreadPool = @import("schedulers/thread_pool.zig").ThreadPool;
pub const RunLoop = @import("schedulers/run_loop.zig").RunLoop;
pub const syncWait = wait.syncWait;

/// Read the process-wide repeat budget (default 16).
pub const getRepeatInlineRounds = @import("algorithms/repeat.zig").getInlineRounds;
/// Set the process-wide repeat budget. Each trampoline frame snapshots it
/// once and runs at least one round, even when the budget is zero.
pub const setRepeatInlineRounds = @import("algorithms/repeat.zig").setInlineRounds;

pub const io = @import("io/root.zig");
pub const IoUring = @import("backends/io_uring/context.zig");
pub const net = @import("net/root.zig");
pub const fs = @import("fs/root.zig");
pub const time = @import("time/root.zig");
pub const sync = @import("sync/root.zig");

test {
    _ = @import("detail/workarounds.zig");
    _ = @import("net/address_lookup.zig");
    _ = @import("net/buffer_lease.zig");
    _ = @import("net/frame_cursor.zig");
    _ = @import("net/framing.zig");
    _ = @import("io/worker.zig");
    _ = @import("sync/wait_queue.zig");
}
