//! Uniform fluent facade. Free functions and methods use the same algorithms.
const ex = @import("../root.zig");

pub fn Sender(comptime Impl: type) type {
    if (isFacade(Impl)) return Impl;
    return struct {
        pub const __zigexec_facade = true;
        pub const Implementation = Impl;
        inner: Impl,
        pub const Values = Impl.Values;
        pub const can_error = @import("../detail/completion_traits.zig").canError(Impl);
        pub fn Operation(comptime R: type) type {
            return @import("receiver.zig").OperationOf(Impl, R);
        }
        const Self = @This();

        const SequenceMethods = @import("../seq/methods.zig").Methods(@This());
        pub const TransformEach = SequenceMethods.TransformEach;
        pub const transformEach = SequenceMethods.transformEach;
        pub const IgnoreAllValues = SequenceMethods.IgnoreAllValues;
        pub const ignoreAllValues = SequenceMethods.ignoreAllValues;

        // Type-level counterparts mirror fluent runtime composition.
        pub fn Then(comptime Callback: type) type {
            return ex.Then(Self, Callback);
        }
        pub fn UponError(comptime Callback: type) type {
            return ex.UponError(Self, Callback);
        }
        pub fn UponStopped(comptime Callback: type) type {
            return ex.UponStopped(Self, Callback);
        }
        pub fn LetValue(comptime Target: type) type {
            return ex.LetValue(Self, Target);
        }
        pub fn LetError(comptime Callback: type) type {
            return ex.LetError(Self, Callback);
        }
        pub fn LetStopped(comptime Callback: type) type {
            return ex.LetStopped(Self, Callback);
        }
        pub fn Bulk(comptime Callback: type) type {
            return ex.Bulk(Self, Callback);
        }
        pub fn Repeat() type {
            return ex.Repeat(Self);
        }
        pub fn RepeatUntil() type {
            return ex.RepeatUntil(Self);
        }
        pub fn StartsOn(comptime Scheduler: type) type {
            return ex.StartsOn(Scheduler, Self);
        }
        pub fn ContinuesOn(comptime Scheduler: type) type {
            return ex.ContinuesOn(Self, Scheduler);
        }
        pub fn WithStopToken() type {
            return ex.WithStopToken(Self);
        }

        pub const Split = ex.Split(Self);
        pub const SplitWithScheduler = ex.SplitWithScheduler(Self);
        pub fn Associate(comptime Token: type) type {
            return ex.Associate(Self, Token);
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            @import("receiver.zig").connectChild(out, self.inner, receiver);
        }
        pub fn then(self: Self, comptime Callback: type, args: anytype) Then(Callback) {
            return ex.then(self, Callback, args);
        }
        pub fn uponError(self: Self, comptime Callback: type, args: anytype) UponError(Callback) {
            return ex.uponError(self, Callback, args);
        }
        pub fn uponStopped(self: Self, comptime Callback: type, args: anytype) UponStopped(Callback) {
            return ex.uponStopped(self, Callback, args);
        }
        pub fn letValue(self: Self, target: anytype, args: anytype) LetValue(if (@TypeOf(target) == type) target else @TypeOf(target)) {
            return ex.letValue(self, target, args);
        }
        pub fn letError(self: Self, comptime Callback: type, args: anytype) LetError(Callback) {
            return ex.letError(self, Callback, args);
        }
        pub fn letStopped(self: Self, comptime Callback: type, args: anytype) LetStopped(Callback) {
            return ex.letStopped(self, Callback, args);
        }
        pub fn bulk(self: Self, count: usize, comptime Callback: type, args: anytype) Bulk(Callback) {
            return ex.bulk(self, count, Callback, args);
        }
        /// Compatibility aliases; prefer repeat / repeatUntil.
        pub const repeatEffect = repeat;
        pub const repeatEffectUntil = repeatUntil;
        pub const RepeatEffect = Repeat;
        pub const RepeatEffectUntil = RepeatUntil;
        pub fn repeat(self: Self) Repeat() {
            return ex.repeat(self);
        }
        pub fn repeatUntil(self: Self) RepeatUntil() {
            return ex.repeatUntil(self);
        }
        pub fn startsOn(self: Self, scheduler: anytype) StartsOn(@TypeOf(scheduler)) {
            return ex.startsOn(scheduler, self);
        }
        pub fn continuesOn(self: Self, scheduler: anytype) ContinuesOn(@TypeOf(scheduler)) {
            return ex.continuesOn(self, scheduler);
        }
        pub fn withStopToken(self: Self, token: ex.StopToken) WithStopToken() {
            return ex.withStopToken(self, token);
        }
        pub fn split(self: Self, allocator: @import("std").mem.Allocator) !Split {
            return ex.split(allocator, self);
        }

        pub fn splitWithScheduler(self: Self, allocator: @import("std").mem.Allocator, scheduler: ex.StartScheduler) !SplitWithScheduler {
            return ex.splitWithScheduler(allocator, self, scheduler);
        }
        pub fn associate(self: Self, token: anytype) Associate(@TypeOf(token)) {
            return ex.associate(self, token);
        }
        pub fn syncWait(self: Self, env: anytype) anyerror!?Values {
            return ex.syncWait(self, env);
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
