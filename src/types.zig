//! Public, exact concrete sender types. Constructors use type arguments only;
//! their instances retain static operation layouts without allocation or erasure.
const fluent = @import("execution/sender.zig");
const meta = @import("meta.zig");
const behavior = @import("protocol/completion_behavior.zig");
const scheduler_contract = @import("protocol/scheduler.zig");
const Transform = @import("algorithms/transform.zig").Transform;
const Let = @import("algorithms/let.zig").Let;
const cb = @import("callbacks/init.zig");

const Sender = fluent.Sender;
pub fn Immediate(comptime Values: type) type {
    return Sender(@import("senders/immediate.zig").Immediate(Values));
}
pub fn Just(comptime value_types: anytype) type {
    return Sender(@import("senders/immediate.zig").ImmediateKind(meta.Values(value_types), .value));
}
pub fn JustError(comptime value_types: anytype) type {
    return Sender(@import("senders/immediate.zig").ImmediateKind(meta.Values(value_types), .err));
}
pub fn JustStopped(comptime value_types: anytype) type {
    return Sender(@import("senders/immediate.zig").ImmediateKind(meta.Values(value_types), .stopped));
}
pub const ReadEnv = Sender(@import("senders/read_env.zig").ReadEnv);
pub const ReadAllocator = Sender(@import("senders/read_allocator.zig").ReadAllocator);
pub const UnlessStopRequested = Just(.{}).UnlessStopRequested;
pub fn VariantSender(comptime Choice: type) type {
    return Sender(@import("senders/variant_sender.zig").VariantSender(Choice));
}

pub fn Then(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(Transform(S, cb.Type(F, arg_types), .value));
}
pub fn UponError(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(Transform(S, cb.Type(F, arg_types), .err));
}
pub fn UponStopped(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(Transform(S, cb.Type(F, arg_types), .stopped));
}
/// Target is a factory callback type/function, a sender type, or a deferred subchain type.
/// `arg_types` lists bound prefix types for a function (`.{}` for none, structs, or senders).
pub fn LetValue(comptime S: type, comptime Target: anytype, comptime arg_types: anytype) type {
    return Sender(@import("algorithms/let_value.zig").LetValue(S, Target, arg_types));
}
pub fn LetError(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(Let(S, cb.Type(F, arg_types), .err));
}
pub fn LetStopped(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(Let(S, cb.Type(F, arg_types), .stopped));
}
pub fn WhenAll(comptime sender_types: anytype) type {
    return Sender(@import("algorithms/when_all.zig").WhenAll(meta.Values(sender_types)));
}
pub const SequenceLast = @import("algorithms/sequence.zig").SequenceLast;
pub const Sequence = @import("algorithms/sequence.zig").Sequence;
pub fn Bulk(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(@import("algorithms/bulk.zig").Bulk(S, cb.Type(F, arg_types)));
}
pub fn WithStopToken(comptime S: type) type {
    return Sender(@import("algorithms/with_stop_token.zig").WithStopToken(S));
}
pub fn Retire(comptime S: type) type {
    return Sender(@import("algorithms/retire.zig").Retire(S));
}
pub fn FinishWith(comptime Input: type, comptime Output: type) type {
    return Sender(@import("algorithms/finish_with.zig").FinishWith(Input, Output));
}
pub fn Schedule(comptime Scheduler: type) type {
    return Sender(scheduler_contract.ScheduleOf(Scheduler));
}
pub fn StartsOn(comptime Scheduler: type, comptime S: type) type {
    return Sender(@import("algorithms/starts_on.zig").StartsOn(Scheduler, S));
}
pub fn ContinuesOn(comptime S: type, comptime Scheduler: type) type {
    return Sender(@import("algorithms/continues_on.zig").ContinuesOn(S, Scheduler));
}
pub fn Repeat(comptime S: type) type {
    return Sender(@import("algorithms/repeat.zig").Repeat(S, false));
}
pub fn RepeatUntil(comptime S: type) type {
    return Sender(@import("algorithms/repeat.zig").Repeat(S, true));
}
/// Input container type preserves tuple indices or named branch tags.
pub fn WhenAny(comptime Senders: type) type {
    return Sender(@import("algorithms/when_any.zig").WhenAny(Senders));
}
pub const Shared = @import("algorithms/split.zig").Shared;
pub const SharedWithScheduler = @import("algorithms/split.zig").SharedWithScheduler;
pub const Associated = @import("algorithms/associate.zig").Associated;
pub const SpawnFuture = @import("consumers/spawn_future.zig").SpawnFuture;

pub fn LetAsyncScope(comptime S: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(@import("algorithms/let_async_scope.zig").LetAsyncScope(S, cb.Type(F, arg_types)));
}

pub fn WriteEnv(comptime S: type, comptime Properties: type) type {
    return Sender(@import("algorithms/write_env.zig").WriteEnv(S, Properties));
}
pub fn Unstoppable(comptime S: type) type {
    return WriteEnv(S, @import("algorithms/write_env.zig").Shield);
}
pub fn On(comptime Scheduler: type, comptime S: type) type {
    return Sender(@import("algorithms/return_to_start.zig").ReturnToStart(StartsOn(Scheduler, S), false));
}
pub fn OnWith(comptime S: type, comptime Scheduler: type, comptime Expression: type) type {
    const Return = scheduler_contract.CompletionScheduler(S);
    const Applied = @TypeOf(@as(Expression, undefined).call(@as(ContinuesOn(S, Scheduler), undefined)));
    return ContinuesOn(Applied, Return);
}
pub fn Affine(comptime S: type) type {
    if (comptime behavior.preservesContext(S, void)) return Sender(S);
    return Sender(@import("algorithms/return_to_start.zig").ReturnToStart(S, true));
}
pub fn ScheduleFrom(comptime Scheduler: type, comptime S: type) type {
    return ContinuesOn(S, Scheduler);
}
const adapt = @import("algorithms/completion_adaptors.zig");
pub fn IntoVariant(comptime S: type) type {
    return Sender(adapt.Adapt(S, .variant));
}
pub fn StoppedAsOptional(comptime S: type) type {
    return Sender(adapt.Adapt(S, .optional));
}
pub fn StoppedAsError(comptime S: type) type {
    return Sender(adapt.Adapt(S, .err));
}
pub fn WhenAllWithVariant(comptime sender_types: anytype) type {
    if (sender_types.len < 2) @compileError("zigexec.whenAllWithVariant: requires at least two senders");
    var children: [sender_types.len]type = undefined;
    for (sender_types, 0..) |S, i| children[i] = IntoVariant(S);
    return WhenAll(children);
}

pub fn BulkChunked(comptime S: type, comptime P: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(@import("algorithms/bulk_policy.zig").Apply(S, P, cb.Type(F, arg_types), true));
}
pub fn BulkUnchunked(comptime S: type, comptime P: type, comptime F: anytype, comptime arg_types: anytype) type {
    return Sender(@import("algorithms/bulk_policy.zig").Apply(S, P, cb.Type(F, arg_types), false));
}
