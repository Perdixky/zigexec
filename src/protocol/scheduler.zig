//! Scheduler methods and the optional success scheduler of a sender.
const Implementation = @import("sender.zig").Implementation;
const Task = @import("../detail/task.zig").Task;

pub fn ScheduleOf(comptime Scheduler: type) type {
    const S = if (@typeInfo(Scheduler) == .pointer) @typeInfo(Scheduler).pointer.child else Scheduler;
    return @typeInfo(@TypeOf(S.schedule)).@"fn".return_type orelse @TypeOf(@as(Scheduler, undefined).schedule());
}

/// A schedule-only scheduler can still be used by startsOn. Only a handle
/// with a compatible submit method may be stored in the runtime environment.
pub fn hasSubmit(comptime Scheduler: type) bool {
    const S = if (@typeInfo(Scheduler) == .pointer) @typeInfo(Scheduler).pointer.child else Scheduler;
    switch (@typeInfo(S)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return false,
    }
    if (!@hasDecl(S, "submit") or @typeInfo(@TypeOf(S.submit)) != .@"fn") return false;
    const f = @typeInfo(@TypeOf(S.submit)).@"fn";
    if (f.param_types.len != 2) return false;
    if (f.param_types[0]) |P| if (P != S and P != *S and P != *const S) return false;
    if (f.param_types[1]) |P| if (P != *Task and P != *const Task) return false;
    const Ret = f.return_type orelse return true;
    return Ret == void or (@typeInfo(Ret) == .error_union and @typeInfo(Ret).error_union.payload == void);
}

pub fn SubmitResult(comptime S: type) type {
    if (!hasSubmit(S)) @compileError("zigexec.scheduler: expected submit(self, *ScheduleTask) returning void or !void");
    const Base = if (@typeInfo(S) == .pointer) @typeInfo(S).pointer.child else S;
    return @typeInfo(@TypeOf(Base.submit)).@"fn".return_type orelse @TypeOf(@as(S, undefined).submit(@as(*Task, undefined)));
}

/// Completion schedulers belong to the successful path of the sender.
/// An adaptor can expose a forwarding method when that path is transparent.
pub fn hasCompletionScheduler(comptime S: type) bool {
    const I = Implementation(S);
    if (@typeInfo(I) != .@"struct" or !@hasDecl(I, "getCompletionScheduler")) return false;
    const info = @typeInfo(@TypeOf(I.getCompletionScheduler));
    if (info != .@"fn") return false;
    const f = info.@"fn";
    if (f.param_types.len != 1) return false;
    const Self = f.param_types[0] orelse I;
    return (Self == I or Self == *const I) and f.return_type != void;
}

pub fn CompletionScheduler(comptime S: type) type {
    if (!hasCompletionScheduler(S))
        @compileError("zigexec.getCompletionScheduler: unknown success scheduler; use schedule or continuesOn before onWith");
    return @TypeOf(@as(Implementation(S), undefined).getCompletionScheduler());
}
