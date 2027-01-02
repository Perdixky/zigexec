//! Linux distribution. The execution API is also available on its own in core.zig.
const core = @import("core.zig");

pub const io = @import("io/root.zig");
pub const IoUring = @import("backends/io_uring/context.zig");
pub const net = @import("net/root.zig");
pub const fs = @import("fs/root.zig");
pub const time = @import("time/root.zig");

pub const protocol = core.protocol;
pub const execution = core.execution;
pub const meta = core.meta;
pub const Values = core.Values;
pub const Immediate = core.Immediate;
pub const Just = core.Just;
pub const JustError = core.JustError;
pub const JustStopped = core.JustStopped;
pub const ReadEnv = core.ReadEnv;
pub const ReadAllocator = core.ReadAllocator;
pub const UnlessStopRequested = core.UnlessStopRequested;
pub const VariantSender = core.VariantSender;
pub const Then = core.Then;
pub const UponError = core.UponError;
pub const UponStopped = core.UponStopped;
pub const AsyncScopeToken = core.AsyncScopeToken;
pub const LetAsyncScope = core.LetAsyncScope;
pub const LetValue = core.LetValue;
pub const LetError = core.LetError;
pub const LetStopped = core.LetStopped;
pub const WhenAll = core.WhenAll;
pub const SequenceLast = core.SequenceLast;
pub const sequenceLast = core.sequenceLast;
pub const Sequence = core.Sequence;
pub const sequence = core.sequence;
pub const WhenAny = core.WhenAny;
pub const Bulk = core.Bulk;
pub const Repeat = core.Repeat;
pub const RepeatUntil = core.RepeatUntil;
pub const WithStopToken = core.WithStopToken;
pub const Retire = core.Retire;
pub const FinishWith = core.FinishWith;
pub const Schedule = core.Schedule;
pub const StartsOn = core.StartsOn;
pub const ContinuesOn = core.ContinuesOn;
pub const WriteEnv = core.WriteEnv;
pub const Unstoppable = core.Unstoppable;
pub const On = core.On;
pub const OnWith = core.OnWith;
pub const getCompletionScheduler = core.getCompletionScheduler;
pub const Affine = core.Affine;
pub const ScheduleFrom = core.ScheduleFrom;
pub const StoppedAsOptional = core.StoppedAsOptional;
pub const StoppedAsError = core.StoppedAsError;
pub const IntoVariant = core.IntoVariant;
pub const WhenAllWithVariant = core.WhenAllWithVariant;
pub const BulkChunked = core.BulkChunked;
pub const BulkUnchunked = core.BulkUnchunked;
pub const Shared = core.Shared;
pub const SharedWithScheduler = core.SharedWithScheduler;
pub const Associated = core.Associated;
pub const SpawnFuture = core.SpawnFuture;
pub const SimpleCountingScope = core.SimpleCountingScope;
pub const CountingScope = core.CountingScope;
pub const spawn = core.spawn;
pub const spawnFuture = core.spawnFuture;
pub const StartScheduler = core.StartScheduler;
pub const ScheduleTask = core.ScheduleTask;
pub const just = core.just;
pub const justMove = core.justMove;
pub const justError = core.justError;
pub const justStopped = core.justStopped;
pub const readAllocator = core.readAllocator;
pub const readEnv = core.readEnv;
pub const unlessStopRequested = core.unlessStopRequested;
pub const variantSender = core.variantSender;
pub const withStopToken = core.withStopToken;
pub const retire = core.retire;
pub const then = core.then;
pub const uponError = core.uponError;
pub const uponStopped = core.uponStopped;
pub const letValue = core.letValue;
pub const letAsyncScope = core.letAsyncScope;
pub const letError = core.letError;
pub const letStopped = core.letStopped;
pub const whenAll = core.whenAll;
pub const whenAny = core.whenAny;
pub const bulk = core.bulk;
pub const repeat = core.repeat;
pub const repeatUntil = core.repeatUntil;
pub const schedule = core.schedule;
pub const startsOn = core.startsOn;
pub const continuesOn = core.continuesOn;
pub const finishWith = core.finishWith;
pub const writeEnv = core.writeEnv;
pub const unstoppable = core.unstoppable;
pub const on = core.on;
pub const onWith = core.onWith;
pub const affine = core.affine;
pub const scheduleFrom = core.scheduleFrom;
pub const stoppedAsOptional = core.stoppedAsOptional;
pub const stoppedAsError = core.stoppedAsError;
pub const intoVariant = core.intoVariant;
pub const whenAllWithVariant = core.whenAllWithVariant;
pub const syncWaitWithVariant = core.syncWaitWithVariant;
pub const parallel = core.parallel;
pub const sequenced = core.sequenced;
pub const bulkChunked = core.bulkChunked;
pub const bulkUnchunked = core.bulkUnchunked;
pub const associate = core.associate;
pub const split = core.split;
pub const splitWithScheduler = core.splitWithScheduler;
pub const InlineScheduler = core.InlineScheduler;
pub const TrampolineScheduler = core.TrampolineScheduler;
pub const ThreadPool = core.ThreadPool;
pub const RunLoop = core.RunLoop;
pub const syncWait = core.syncWait;
pub const getRepeatInlineRounds = core.getRepeatInlineRounds;
pub const setRepeatInlineRounds = core.setRepeatInlineRounds;
pub const sync = core.sync;

test "the Linux entry point includes the entire execution API" {
    comptime {
        for (@typeInfo(core).@"struct".decl_names) |name| {
            if (!@hasDecl(@This(), name)) @compileError("missing execution export " ++ name);
        }
    }
}

test {
    _ = @import("net/address_lookup.zig");
    _ = @import("net/buffer_lease.zig");
    _ = @import("net/frame_cursor.zig");
    _ = @import("net/framing.zig");
    _ = @import("io/worker.zig");
}
