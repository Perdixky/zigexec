//! Uniform fluent facade. Free functions and methods use the same algorithms.
const std = @import("std");
const isFacade = contract.isFacade;
const cb = @import("../callbacks/init.zig");
const adapt = @import("../algorithms/adaptors.zig");
const types = @import("../types.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const contract = @import("../protocol/sender.zig");
const tokens = @import("../protocol/stop_token.zig");
const transform = @import("../algorithms/transform.zig");
const let_algo = @import("../algorithms/let.zig");
const let_value = @import("../algorithms/let_value.zig");

pub fn Sender(comptime Impl: type) type {
    return if (isFacade(Impl)) Impl else Facade(Impl);
}

pub fn Facade(comptime Impl: type) type {
    return struct {
        pub const Implementation = Impl;

        inner: Impl,
        pub const Values = Impl.Values;
        pub const CompletionBehavior = behavior.CompletionBehaviorOf(Impl);
        pub fn Operation(comptime R: type) type {
            return operation_contract.OperationOf(Impl, R);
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
        pub fn LetAsyncScope(comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.LetAsyncScope(Self, Callback, arg_types);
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
        pub fn BulkChunked(comptime P: type, comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.BulkChunked(Self, P, Callback, arg_types);
        }
        pub fn BulkUnchunked(comptime P: type, comptime Callback: anytype, comptime arg_types: anytype) type {
            return types.BulkUnchunked(Self, P, Callback, arg_types);
        }
        pub const Repeat = types.Repeat(Self);
        pub const RepeatUntil = types.RepeatUntil(Self);
        pub fn StartsOn(comptime Scheduler: type) type {
            return types.StartsOn(Scheduler, Self);
        }
        pub fn ContinuesOn(comptime Scheduler: type) type {
            return types.ContinuesOn(Self, Scheduler);
        }
        pub fn WriteEnv(comptime P: type) type {
            return types.WriteEnv(Self, P);
        }
        pub fn On(comptime Scheduler: type) type {
            return types.On(Scheduler, Self);
        }
        pub fn OnWith(comptime Scheduler: type, comptime Expression: type) type {
            return types.OnWith(Self, Scheduler, Expression);
        }
        pub const UnlessStopRequested = Sender(@import("../senders/unless_stop_requested.zig").Guard(Self));
        pub const Unstoppable = types.Unstoppable(Self);
        pub const Affine = types.Affine(Self);
        pub const IntoVariant = types.IntoVariant(Self);
        pub const StoppedAsOptional = types.StoppedAsOptional(Self);
        pub const StoppedAsError = types.StoppedAsError(Self);
        pub const WithStopToken = types.WithStopToken(Self);
        pub const Retire = types.Retire(Self);
        pub fn FinishWith(comptime Output: type) type {
            return types.FinishWith(Self, Output);
        }
        pub fn WithTimeout(comptime Context: type) type {
            return @TypeOf(@as(Context, undefined).withTimeout(@as(Self, undefined), 0));
        }
        pub fn WithDeadline(comptime Context: type) type {
            return @TypeOf(@as(Context, undefined).withDeadline(@as(Self, undefined), undefined));
        }
        pub const Shared = types.Shared(Self);
        pub fn Associated(comptime Token: type) type {
            return types.Associated(Self, Token);
        }

        pub fn connectInto(self: *Self, out: anytype, receiver: anytype) void {
            @import("receiver.zig").connectFrom(out, &self.inner, receiver);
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
        pub fn letAsyncScope(self: Self, target: anytype, args: anytype) LetAsyncScope(@TypeOf(let_value.captureFor("letAsyncScope", target, args)), .{}) {
            return .{ .inner = .{ .sender = self, .callback = let_value.captureFor("letAsyncScope", target, args) } };
        }
        pub fn letError(self: Self, target: anytype, args: anytype) LetError(@TypeOf(let_value.captureFor("letError", target, args)), .{}) {
            return asSender(let_algo.letError(self, let_value.captureFor("letError", target, args)));
        }
        pub fn letStopped(self: Self, target: anytype, args: anytype) LetStopped(@TypeOf(let_value.captureFor("letStopped", target, args)), .{}) {
            return asSender(let_algo.letStopped(self, let_value.captureFor("letStopped", target, args)));
        }
        pub fn bulk(self: Self, count: usize, comptime callback: anytype, args: anytype) Bulk(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return asSender(@import("../algorithms/bulk.zig").bulk(self, count, cb.init(callback, args)));
        }
        pub fn bulkChunked(self: Self, policy: anytype, count: usize, comptime callback: anytype, args: anytype) BulkChunked(@TypeOf(policy), cb.Resolved(callback, @TypeOf(args)), .{}) {
            return @import("../algorithms/bulk_policy.zig").bulkChunked(self, policy, count, callback, args);
        }
        pub fn bulkUnchunked(self: Self, policy: anytype, count: usize, comptime callback: anytype, args: anytype) BulkUnchunked(@TypeOf(policy), cb.Resolved(callback, @TypeOf(args)), .{}) {
            return @import("../algorithms/bulk_policy.zig").bulkUnchunked(self, policy, count, callback, args);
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
        pub fn writeEnv(self: Self, properties: anytype) WriteEnv(@TypeOf(properties)) {
            return adapt.writeEnv(self, properties);
        }
        pub fn unlessStopRequested(self: Self) UnlessStopRequested {
            return .{ .inner = .{ .sender = self } };
        }
        pub fn unstoppable(self: Self) Unstoppable {
            return adapt.unstoppable(self);
        }
        pub fn on(self: Self, scheduler: anytype) On(@TypeOf(scheduler)) {
            return adapt.on(scheduler, self);
        }
        pub fn onWith(self: Self, scheduler: anytype, expression: anytype) OnWith(@TypeOf(scheduler), @TypeOf(expression)) {
            return adapt.onWith(self, scheduler, expression);
        }
        pub fn affine(self: Self) Affine {
            return adapt.affine(self);
        }
        pub fn intoVariant(self: Self) IntoVariant {
            return adapt.intoVariant(self);
        }
        pub fn stoppedAsOptional(self: Self) StoppedAsOptional {
            return adapt.stoppedAsOptional(self);
        }
        pub fn stoppedAsError(self: Self, err: anyerror) StoppedAsError {
            return adapt.stoppedAsError(self, err);
        }
        pub fn syncWaitWithVariant(self: Self, env: anytype) anyerror!?contract.ValueOf(IntoVariant) {
            return adapt.syncWaitWithVariant(self, env);
        }
        pub fn withStopToken(self: Self, token: tokens.StopToken) WithStopToken {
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
            return context.withTimeout(self, nanoseconds);
        }
        pub fn withDeadline(self: Self, context: anytype, deadline: @TypeOf(context.*).Instant) WithDeadline(@TypeOf(context)) {
            return context.withDeadline(self, deadline);
        }
        pub fn split(self: Self, allocator: std.mem.Allocator) !Shared {
            return @import("../algorithms/split.zig").split(allocator, self);
        }
        pub fn splitWithScheduler(self: Self, allocator: std.mem.Allocator, scheduler: anytype) !types.SharedWithScheduler(Self, @TypeOf(scheduler)) {
            return @import("../algorithms/split.zig").splitWithScheduler(allocator, self, scheduler);
        }
        pub fn associate(self: Self, token: anytype) Associated(@TypeOf(token)) {
            return @import("../algorithms/associate.zig").associate(self, token);
        }
        pub fn syncWait(self: Self, env: anytype) anyerror!?Values {
            return @import("../consumers/sync_wait.zig").syncWait(self, env);
        }
        pub fn deinit(self: *Self) void {
            if (comptime !contract.hasRelease(Impl, "deinit"))
                @compileError("zigexec.execution.sender.Sender.deinit: " ++ @typeName(Impl) ++ " does not own pre-connect resources");
            self.inner.deinit();
        }
        pub fn move(self: *Self) Self {
            return .{ .inner = @import("ownership.zig").moveSlot(&self.inner) };
        }
        pub fn isEngaged(self: Self) bool {
            if (comptime !contract.hasQuery(Impl, "isEngaged"))
                @compileError("zigexec.execution.sender.Sender.isEngaged: " ++ @typeName(Impl) ++ " does not expose engagement state");
            return self.inner.isEngaged();
        }
        pub fn clone(self: *const Self) Self {
            if (comptime !contract.isCloneable(Impl))
                @compileError("zigexec.execution.sender.Sender.clone: sender does not support cloning");
            return .{ .inner = self.inner.clone() };
        }
    };
}

/// Give any custom sender the fluent API without changing its protocol.
pub fn asSender(implementation: anytype) Sender(@TypeOf(implementation)) {
    if (comptime isFacade(@TypeOf(implementation))) return implementation;
    return .{ .inner = implementation };
}
