//! Type-erased scheduler handle for the runtime Env boundary.
//! Small by-value scheduler handles (such as InlineScheduler, ThreadPool.Scheduler,
//! RunLoop.Scheduler, and IoUring.Scheduler) are stored inline so passing either a
//! value or `&temporary` never dangles. Larger or stateful pointer-receiver
//! schedulers are borrowed by pointer and must remain stable until work finishes.
const contract = @import("../protocol/scheduler.zig");
const Task = @import("../detail/task.zig").Task;
const scheduled = @import("../detail/scheduled.zig");
const Self = @This();

storage: usize,
submit_fn: *const fn (usize, *Task) anyerror!void,

/// Capture a typed handle from a stable operation slot. Pointer-receiver
/// schedulers borrow the slot, just as they do at the dynamic boundary.
pub fn Handle(comptime S: type) type {
    if (@typeInfo(S) == .pointer or isInlineHandle(S)) return S;
    return *S;
}

pub fn capture(slot: anytype) Handle(@TypeOf(slot.*)) {
    return if (Handle(@TypeOf(slot.*)) == @TypeOf(slot.*)) slot.* else slot;
}

fn isInlineHandle(comptime S: type) bool {
    if (@sizeOf(S) > @sizeOf(usize) or @alignOf(S) > @alignOf(usize)) return false;
    if (!contract.hasSubmit(S)) return false;
    const fn_info = @typeInfo(@TypeOf(S.submit)).@"fn";
    return fn_info.param_types.len == 2 and fn_info.param_types[0] == S;
}

fn callSubmit(scheduler: anytype, task: *Task) anyerror!void {
    const S = @TypeOf(scheduler);
    const ret = contract.SubmitResult(S);
    if (comptime @typeInfo(ret) == .error_union) {
        return scheduler.submit(task);
    } else {
        scheduler.submit(task);
    }
}

pub fn init(scheduler_or_ptr: anytype) Self {
    const T = @TypeOf(scheduler_or_ptr);
    if (@typeInfo(T) == .pointer) {
        if (@typeInfo(T).pointer.size != .one)
            @compileError("zigexec.StartScheduler.init: pass a scheduler handle or a single-item pointer to a stable scheduler");
        const S = @typeInfo(T).pointer.child;
        if (comptime isInlineHandle(S)) return initInline(S, scheduler_or_ptr.*);
        const Bridge = struct {
            fn submit(raw: usize, task: *Task) anyerror!void {
                const ptr: T = @ptrFromInt(raw);
                return callSubmit(ptr, task);
            }
        };
        return .{ .storage = @intFromPtr(scheduler_or_ptr), .submit_fn = Bridge.submit };
    }
    if (comptime isInlineHandle(T)) return initInline(T, scheduler_or_ptr);
    @compileError("zigexec.StartScheduler.init: pass a pointer to a stable scheduler");
}

fn initInline(comptime S: type, value: S) Self {
    var word: usize = 0;
    if (comptime @sizeOf(S) > 0) {
        @as(*S, @ptrCast(@alignCast(&word))).* = value;
    }
    const Bridge = struct {
        fn submit(raw: usize, task: *Task) anyerror!void {
            var copy: usize = raw;
            const handle: S = if (comptime @sizeOf(S) == 0)
                undefined
            else
                @as(*const S, @ptrCast(@alignCast(&copy))).*;
            return callSubmit(handle, task);
        }
    };
    return .{ .storage = word, .submit_fn = Bridge.submit };
}

pub fn submit(self: Self, task: *Task) anyerror!void {
    return self.submit_fn(self.storage, task);
}

pub const Schedule = scheduled.Schedule(Self);
pub fn schedule(self: Self) Schedule {
    return scheduled.schedule(self);
}
