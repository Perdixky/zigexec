//! Zig-native sender/receiver execution, inspired by P2300 and NVIDIA stdexec.
const core = @import("execution/protocol.zig");
const wait = @import("consumers/sync_wait.zig");
const fluent = @import("execution/sender.zig");
const transform = @import("algorithms/transform.zig");
const let_algo = @import("algorithms/let.zig");
const initCallback = @import("callbacks/init.zig").init;
const types = @import("types.zig");

pub const meta = @import("meta.zig");
pub const Values = meta.Values;
pub const Sender = types.Sender;
pub const Immediate = types.Immediate;
pub const Just = types.Just;
pub const JustError = types.JustError;
pub const JustStopped = types.JustStopped;
pub const ReadEnv = types.ReadEnv;
pub const ReadAllocator = types.ReadAllocator;
pub const Then = types.Then;
pub const UponError = types.UponError;
pub const UponStopped = types.UponStopped;
pub const LetValue = types.LetValue;
pub const LetError = types.LetError;
pub const LetStopped = types.LetStopped;
pub const WhenAll = types.WhenAll;
pub const WhenAny = types.WhenAny;
pub const Bulk = types.Bulk;
pub const Repeat = types.Repeat;
pub const RepeatUntil = types.RepeatUntil;
pub const WithStopToken = types.WithStopToken;
pub const Schedule = types.Schedule;
pub const StartsOn = types.StartsOn;
pub const ContinuesOn = types.ContinuesOn;
pub const Shared = types.Shared;
pub const Associated = types.Associated;

pub const Upstream = @import("expressions/upstream.zig").Upstream;
pub const upstream = @import("expressions/upstream.zig").upstream;
pub const Fn = @import("callbacks/function.zig").Fn;
pub const Bind = @import("callbacks/bind.zig").Bind;
pub const bind = @import("callbacks/bind.zig").bind;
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
pub const Scope = core.Scope;
pub const SimpleCountingScope = @import("scopes/simple_counting_scope.zig");
pub const CountingScope = @import("scopes/counting_scope.zig");
pub const spawn = @import("consumers/spawn.zig").spawn;
pub const StartScheduler = @import("schedulers/start_scheduler.zig");
pub const ScheduleTask = @import("detail/task.zig").Task;
pub const connectInto = core.connectInto;
pub const TypedReceiver = core.TypedReceiver;
pub const start = core.start;
pub const cleanupOperation = core.cleanupOperation;
pub const cleanupOperations = core.cleanupOperations;

pub fn just(values: anytype) Just(@typeInfo(@import("detail/tuple.zig").ValueTuple(@TypeOf(values))).@"struct".field_types) {
    return asSender(@import("senders/immediate.zig").just(values));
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
pub fn withStopToken(sender: anytype, token: StopToken) WithStopToken(@TypeOf(sender)) {
    return asSender(@import("algorithms/with_stop_token.zig").withStopToken(sender, token));
}
pub fn then(sender: anytype, comptime Callback: type, args: anytype) Then(@TypeOf(sender), Callback) {
    return asSender(transform.then(sender, initCallback(Callback, args)));
}
pub fn uponError(sender: anytype, comptime Callback: type, args: anytype) UponError(@TypeOf(sender), Callback) {
    return asSender(transform.uponError(sender, initCallback(Callback, args)));
}
pub fn uponStopped(sender: anytype, comptime Callback: type, args: anytype) UponStopped(@TypeOf(sender), Callback) {
    return asSender(transform.uponStopped(sender, initCallback(Callback, args)));
}
/// After success, call a factory type initialized with args, bind an upstream()
/// subchain, or start an existing sender. Subchains and senders require .{} args;
/// an existing sender ignores upstream values. Errors/stops bypass the target.
pub fn letValue(sender: anytype, target: anytype, args: anytype) LetValue(@TypeOf(sender), if (@TypeOf(target) == type) target else @TypeOf(target)) {
    return asSender(@import("algorithms/let_value.zig").letValue(sender, target, args));
}
pub fn letError(sender: anytype, comptime Callback: type, args: anytype) LetError(@TypeOf(sender), Callback) {
    return asSender(let_algo.letError(sender, initCallback(Callback, args)));
}
pub fn letStopped(sender: anytype, comptime Callback: type, args: anytype) LetStopped(@TypeOf(sender), Callback) {
    return asSender(let_algo.letStopped(sender, initCallback(Callback, args)));
}
pub fn whenAll(senders_tuple: anytype) WhenAll(@typeInfo(@TypeOf(senders_tuple)).@"struct".field_types) {
    const Tuple = Values(@typeInfo(@TypeOf(senders_tuple)).@"struct".field_types);
    return asSender(@import("algorithms/when_all.zig").whenAll(@as(Tuple, senders_tuple)));
}
pub fn whenAny(senders: anytype) WhenAny(@TypeOf(senders)) {
    return asSender(@import("algorithms/when_any.zig").whenAny(senders));
}
pub fn bulk(sender: anytype, count: usize, comptime Callback: type, args: anytype) Bulk(@TypeOf(sender), Callback) {
    return asSender(@import("algorithms/bulk.zig").bulk(sender, count, initCallback(Callback, args)));
}
pub fn repeat(sender: anytype) Repeat(@TypeOf(sender)) {
    return asSender(@import("algorithms/repeat.zig").Repeat(@TypeOf(sender), false){ .sender = sender });
}
pub fn repeatUntil(sender: anytype) RepeatUntil(@TypeOf(sender)) {
    return asSender(@import("algorithms/repeat.zig").Repeat(@TypeOf(sender), true){ .sender = sender });
}
pub fn schedule(scheduler: anytype) Schedule(@TypeOf(scheduler)) {
    return asSender(scheduler.schedule());
}
pub fn startsOn(scheduler: anytype, sender: anytype) StartsOn(@TypeOf(scheduler), @TypeOf(sender)) {
    return asSender(@import("algorithms/starts_on.zig").startsOn(scheduler, sender));
}
pub fn continuesOn(sender: anytype, scheduler: anytype) ContinuesOn(@TypeOf(sender), @TypeOf(scheduler)) {
    return asSender(@import("algorithms/continues_on.zig").continuesOn(sender, scheduler));
}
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
pub const seq = @import("seq/root.zig");
pub const time = @import("time/root.zig");
pub const pipe = @import("io/pipe.zig");
pub const sync = @import("sync/root.zig");

test {
    _ = @import("net/address_lookup.zig");
    _ = @import("net/framing.zig");
    _ = @import("io/worker.zig");
    _ = @import("seq/pull.zig");
    _ = @import("scopes/driver.zig");
}
