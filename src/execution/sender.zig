//! Uniform fluent facade. Free functions and methods use the same algorithms.
const ex = @import("../root.zig");
const cb = @import("../callbacks/init.zig");

pub fn Sender(comptime Impl: type) type {
    if (isFacade(Impl)) return Impl;
    return struct {
        /// Mark this type as a fluent facade.
        pub const __zigexec_facade = true;
        pub const Implementation = Impl;

        inner: Impl,
        pub const Values = Impl.Values;
        pub const can_error = @import("../detail/completion_traits.zig").canError(Impl);
        pub const one_shot = @import("../detail/completion_traits.zig").isOneShot(Impl);
        pub fn Operation(comptime R: type) type {
            return @import("receiver.zig").OperationOf(Impl, R);
        }
        const Self = @This();

        /// Type-level counterparts mirror fluent runtime composition.
        pub fn Then(comptime Callback: anytype, comptime arg_types: anytype) type {
            return ex.Then(Self, Callback, arg_types);
        }
        pub fn UponError(comptime Callback: anytype, comptime arg_types: anytype) type {
            return ex.UponError(Self, Callback, arg_types);
        }
        pub fn UponStopped(comptime Callback: anytype, comptime arg_types: anytype) type {
            return ex.UponStopped(Self, Callback, arg_types);
        }
        pub fn LetValue(comptime Target: anytype, comptime arg_types: anytype) type {
            return ex.LetValue(Self, Target, arg_types);
        }
        pub fn LetError(comptime Callback: anytype, comptime arg_types: anytype) type {
            return ex.LetError(Self, Callback, arg_types);
        }
        pub fn LetStopped(comptime Callback: anytype, comptime arg_types: anytype) type {
            return ex.LetStopped(Self, Callback, arg_types);
        }
        pub fn Bulk(comptime Callback: anytype, comptime arg_types: anytype) type {
            return ex.Bulk(Self, Callback, arg_types);
        }
        pub const Repeat = ex.Repeat(Self);
        pub const RepeatUntil = ex.RepeatUntil(Self);
        pub fn StartsOn(comptime Scheduler: type) type {
            return ex.StartsOn(Scheduler, Self);
        }
        pub fn ContinuesOn(comptime Scheduler: type) type {
            return ex.ContinuesOn(Self, Scheduler);
        }
        pub const WithStopToken = ex.WithStopToken(Self);
        pub const Retire = ex.Retire(Self);
        pub fn FinishWith(comptime Output: type) type {
            return ex.FinishWith(Self, Output);
        }
        pub fn WithTimeout(comptime Context: type) type {
            return ex.time.WithTimeout(Context, Self);
        }
        pub fn WithDeadline(comptime Context: type) type {
            return ex.time.WithDeadline(Context, Self);
        }
        pub const Shared = ex.Shared(Self);
        pub fn Associated(comptime Token: type) type {
            return ex.Associated(Self, Token);
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            @import("receiver.zig").connectChild(out, self.inner, receiver);
        }
        pub fn then(self: Self, comptime callback: anytype, args: anytype) Then(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return ex.then(self, callback, args);
        }
        pub fn uponError(self: Self, comptime callback: anytype, args: anytype) UponError(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return ex.uponError(self, callback, args);
        }
        pub fn uponStopped(self: Self, comptime callback: anytype, args: anytype) UponStopped(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return ex.uponStopped(self, callback, args);
        }
        pub fn letValue(
            self: Self,
            target: anytype,
            args: anytype,
        ) LetValue(if (@TypeOf(target) == type) target else if (@typeInfo(@TypeOf(target)) == .@"fn") cb.Resolved(target, @TypeOf(args)) else @TypeOf(target), .{}) {
            return ex.letValue(self, target, args);
        }
        pub fn letError(self: Self, comptime callback: anytype, args: anytype) LetError(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return ex.letError(self, callback, args);
        }
        pub fn letStopped(self: Self, comptime callback: anytype, args: anytype) LetStopped(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return ex.letStopped(self, callback, args);
        }
        pub fn bulk(self: Self, count: usize, comptime callback: anytype, args: anytype) Bulk(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return ex.bulk(self, count, callback, args);
        }
        pub fn repeat(self: Self) Repeat {
            return ex.repeat(self);
        }
        pub fn repeatUntil(self: Self) RepeatUntil {
            return ex.repeatUntil(self);
        }
        pub fn startsOn(self: Self, scheduler: anytype) StartsOn(@TypeOf(scheduler)) {
            return ex.startsOn(scheduler, self);
        }
        pub fn continuesOn(self: Self, scheduler: anytype) ContinuesOn(@TypeOf(scheduler)) {
            return ex.continuesOn(self, scheduler);
        }
        pub fn withStopToken(self: Self, token: ex.StopToken) WithStopToken {
            return ex.withStopToken(self, token);
        }
        pub fn retire(self: Self) Retire {
            return ex.retire(self);
        }
        pub fn finishWith(self: Self, output: anytype) FinishWith(@TypeOf(output)) {
            return ex.finishWith(self, output);
        }
        pub fn withTimeout(self: Self, context: anytype, nanoseconds: u64) WithTimeout(@TypeOf(context)) {
            return ex.time.withTimeout(context, self, nanoseconds);
        }
        pub fn withDeadline(self: Self, context: anytype, deadline: ex.time.Instant) WithDeadline(@TypeOf(context)) {
            return ex.time.withDeadline(context, self, deadline);
        }
        pub fn split(self: Self, allocator: @import("std").mem.Allocator) !Shared {
            return ex.split(allocator, self);
        }
        pub fn splitWithScheduler(self: Self, allocator: @import("std").mem.Allocator, scheduler: ex.StartScheduler) !Shared {
            return ex.splitWithScheduler(allocator, self, scheduler);
        }
        pub fn associate(self: Self, token: anytype) Associated(@TypeOf(token)) {
            return ex.associate(self, token);
        }
        pub fn syncWait(self: Self, env: anytype) anyerror!?Values {
            return ex.syncWait(self, env);
        }
        pub fn deinit(self: *Self) void {
            if (comptime !@hasDecl(Impl, "deinit"))
                @compileError("zigexec.Sender.deinit: " ++ @typeName(Impl) ++ " does not own pre-connect resources");
            self.inner.deinit();
        }
        pub fn move(self: *Self) Self {
            if (comptime !@hasDecl(Impl, "move"))
                @compileError("zigexec.Sender.move: " ++ @typeName(Impl) ++ " does not support moving ownership");
            return .{ .inner = self.inner.move() };
        }
        pub fn isEngaged(self: Self) bool {
            if (comptime !@hasDecl(Impl, "isEngaged"))
                @compileError("zigexec.Sender.isEngaged: " ++ @typeName(Impl) ++ " does not expose engagement state");
            return self.inner.isEngaged();
        }
        pub fn clone(self: *const Self) Self {
            if (comptime !@hasDecl(Impl, "clone"))
                @compileError("zigexec.Sender.clone: " ++ @typeName(Impl) ++ " does not support cloning");
            return .{ .inner = self.inner.clone() };
        }
    };
}

/// Give any custom sender the fluent API without changing its protocol.
pub fn asSender(implementation: anytype) Sender(@TypeOf(implementation)) {
    if (comptime isFacade(@TypeOf(implementation))) return implementation;
    return .{ .inner = implementation };
}

fn isFacade(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__zigexec_facade");
}
