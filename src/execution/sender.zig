//! Uniform fluent facade. Free functions and methods use the same algorithms.
const std = @import("std");
const cb = @import("../callbacks/init.zig");
const types = @import("../types.zig");
const core = @import("protocol.zig");
const traits = @import("../detail/completion_traits.zig");
const transform = @import("../algorithms/transform.zig");
const let_algo = @import("../algorithms/let.zig");
const let_value = @import("../algorithms/let_value.zig");
const time = @import("../time/root.zig");
const StartScheduler = @import("../schedulers/start_scheduler.zig");

pub fn Sender(comptime Impl: type) type {
    if (isFacade(Impl)) return Impl;
    return struct {
        /// Mark this type as a fluent facade.
        pub const __zigexec_facade = true;
        pub const Implementation = Impl;

        inner: Impl,
        pub const Values = Impl.Values;
        pub const can_error = traits.canError(Impl);
        pub const one_shot = traits.isOneShot(Impl);
        pub fn Operation(comptime R: type) type {
            return @import("receiver.zig").OperationOf(Impl, R);
        }
        const Self = @This();

        /// Type-level counterparts mirror fluent runtime composition.
        pub fn Then(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.Then(Self, Callback, arg_types);
        }
        pub fn UponError(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.UponError(Self, Callback, arg_types);
        }
        pub fn UponStopped(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.UponStopped(Self, Callback, arg_types);
        }
        pub fn LetValue(comptime Target: anytype, comptime arg_types: anytype) type {
            return types.LetValue(Self, Target, arg_types);
        }
        pub fn LetError(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.LetError(Self, Callback, arg_types);
        }
        pub fn LetStopped(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.LetStopped(Self, Callback, arg_types);
        }
        pub fn Bulk(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.Bulk(Self, Callback, arg_types);
        }
        pub const Repeat = types.Repeat(Self);
        pub const RepeatUntil = types.RepeatUntil(Self);
        pub fn StartsOn(comptime Scheduler: type) type {
            return types.StartsOn(Scheduler, Self);
        }
        pub fn ContinuesOn(comptime Scheduler: type) type {
            return types.ContinuesOn(Self, Scheduler);
        }
        pub const WithStopToken = types.WithStopToken(Self);
        pub const Retire = types.Retire(Self);
        pub fn FinishWith(comptime Output: type) type {
            return types.FinishWith(Self, Output);
        }
        pub fn WithTimeout(comptime Context: type) type {
            return time.WithTimeout(Context, Self);
        }
        pub fn WithDeadline(comptime Context: type) type {
            return time.WithDeadline(Context, Self);
        }
        pub const Shared = types.Shared(Self);
        pub fn Associated(comptime Token: type) type {
            return types.Associated(Self, Token);
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            @import("receiver.zig").connectChild(out, self.inner, receiver);
        }
        pub fn then(self: Self, comptime callback: anytype, args: anytype) Then(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(transform.then(self, cb.init(callback, args)));
        }
        pub fn uponError(self: Self, comptime callback: anytype, args: anytype) UponError(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(transform.uponError(self, cb.init(callback, args)));
        }
        pub fn uponStopped(self: Self, comptime callback: anytype, args: anytype) UponStopped(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(transform.uponStopped(self, cb.init(callback, args)));
        }
        pub fn letValue(
            self: Self,
            target: anytype,
            args: anytype,
        ) LetValue(@TypeOf(let_value.capture(target, args)), .{}) {
            return asSender(let_value.letValue(self, target, args));
        }
        pub fn letError(self: Self, comptime callback: anytype, args: anytype) LetError(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(let_algo.letError(self, cb.init(callback, args)));
        }
        pub fn letStopped(self: Self, comptime callback: anytype, args: anytype) LetStopped(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(let_algo.letStopped(self, cb.init(callback, args)));
        }
        pub fn bulk(self: Self, count: usize, comptime callback: anytype, args: anytype) Bulk(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(@import("../algorithms/bulk.zig").bulk(self, count, cb.init(callback, args)));
        }
        pub fn repeat(self: Self) Repeat {
            return asSender(@import("../algorithms/repeat.zig").Repeat(Self, false){ .sender = self });
        }
        pub fn repeatUntil(self: Self) RepeatUntil {
            return asSender(@import("../algorithms/repeat.zig").Repeat(Self, true){ .sender = self });
        }
        pub fn startsOn(self: Self, scheduler: anytype) StartsOn(@TypeOf(scheduler)) {
            return asSender(@import("../algorithms/starts_on.zig").startsOn(scheduler, self));
        }
        pub fn continuesOn(self: Self, scheduler: anytype) ContinuesOn(@TypeOf(scheduler)) {
            return asSender(@import("../algorithms/continues_on.zig").continuesOn(self, scheduler));
        }
        pub fn withStopToken(self: Self, token: core.StopToken) WithStopToken {
            return asSender(@import("../algorithms/with_stop_token.zig").withStopToken(self, token));
        }
        pub fn retire(self: Self) Retire {
            return asSender(@import("../algorithms/retire.zig").retire(self));
        }
        pub fn finishWith(self: Self, output: anytype) FinishWith(@TypeOf(output)) {
            return asSender(@import("../algorithms/finish_with.zig").FinishWith(Self, @TypeOf(output)){
                .input = self,
                .output = output,
            });
        }
        pub fn withTimeout(self: Self, context: anytype, nanoseconds: u64) WithTimeout(@TypeOf(context)) {
            return time.withTimeout(context, self, nanoseconds);
        }
        pub fn withDeadline(self: Self, context: anytype, deadline: time.Instant) WithDeadline(@TypeOf(context)) {
            return time.withDeadline(context, self, deadline);
        }
        pub fn split(self: Self, allocator: std.mem.Allocator) !Shared {
            return @import("../algorithms/split.zig").split(allocator, self);
        }
        pub fn splitWithScheduler(self: Self, allocator: std.mem.Allocator, scheduler: StartScheduler) !Shared {
            return @import("../algorithms/split.zig").splitWithScheduler(allocator, self, scheduler);
        }
        pub fn associate(self: Self, token: anytype) Associated(@TypeOf(token)) {
            return @import("../algorithms/associate.zig").associate(self, token);
        }
        pub fn syncWait(self: Self, env: anytype) anyerror!?Values {
            return @import("../consumers/sync_wait.zig").syncWait(self, env);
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
