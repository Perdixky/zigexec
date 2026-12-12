//! Deferred expression graph. Runtime captures are stored by value, while the
//! graph and callbacks are types. Binding supplies the nearest letValue input.
const types = @import("../types.zig");
const time = @import("../time/root.zig");
const cb = @import("../callbacks/init.zig");
const core = @import("../execution/protocol.zig");
const continuation = @import("../algorithms/let_value.zig");
const Kind = enum { then, let_value, upon_error, upon_stopped, let_error, let_stopped, starts_on, continues_on, with_stop_token, retire, with_timeout, with_deadline, bulk, repeat, repeat_until };

pub fn Expression(comptime Impl: type) type {
    return struct {
        inner: Impl,
        pub const __zigexec_expression = true;
        pub const needs_discard = core.senderNeedsDiscard(Impl);
        const Self = @This();
        pub fn discard(self: *Self) void {
            core.discardSender(&self.inner);
        }
        pub fn Bound(comptime Input: type) type {
            return Impl.Bound(Input);
        }
        /// Apply this pipeline as a sender adaptor closure.
        pub fn call(self: Self, sender: anytype) Impl.Applied(@TypeOf(sender)) {
            return self.inner.apply(sender);
        }
        pub fn bindInput(self: Self, input: anytype) Bound(@typeInfo(@TypeOf(input)).pointer.child) {
            return self.inner.bindInput(input);
        }

        pub fn Then(comptime Callback: anytype, comptime arg_types: anytype) type {
            return Step(Self, cb.Type(Callback, arg_types), .then);
        }
        pub fn LetValue(comptime Target: anytype, comptime arg_types: anytype) type {
            return Step(Self, cb.Type(Target, arg_types), .let_value);
        }
        pub fn UponError(comptime Callback: anytype, comptime arg_types: anytype) type {
            return Step(Self, cb.Type(Callback, arg_types), .upon_error);
        }
        pub fn UponStopped(comptime Callback: anytype, comptime arg_types: anytype) type {
            return Step(Self, cb.Type(Callback, arg_types), .upon_stopped);
        }
        pub fn LetError(comptime Callback: anytype, comptime arg_types: anytype) type {
            return Step(Self, cb.Type(Callback, arg_types), .let_error);
        }
        pub fn LetStopped(comptime Callback: anytype, comptime arg_types: anytype) type {
            return Step(Self, cb.Type(Callback, arg_types), .let_stopped);
        }
        pub fn StartsOn(comptime Scheduler: type) type {
            return Step(Self, Scheduler, .starts_on);
        }
        pub fn ContinuesOn(comptime Scheduler: type) type {
            return Step(Self, Scheduler, .continues_on);
        }
        pub fn Bulk(comptime Callback: anytype, comptime arg_types: anytype) type {
            return Step(Self, BulkState(cb.Type(Callback, arg_types)), .bulk);
        }
        pub const WithStopToken = Step(Self, core.StopToken, .with_stop_token);
        pub const Retire = Step(Self, void, .retire);
        pub fn WithTimeout(comptime Context: type) type {
            return Step(Self, TimeoutState(Context), .with_timeout);
        }
        pub fn WithDeadline(comptime Context: type) type {
            return Step(Self, DeadlineState(Context), .with_deadline);
        }
        pub const Repeat = Step(Self, void, .repeat);
        pub const RepeatUntil = Step(Self, void, .repeat_until);

        pub fn then(self: Self, comptime callback: anytype, args: anytype) Then(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return step(self, cb.init(callback, args), .then);
        }
        pub fn letValue(
            self: Self,
            target: anytype,
            args: anytype,
        ) LetValue(@TypeOf(continuation.capture(target, args)), .{}) {
            return step(self, continuation.capture(target, args), .let_value);
        }
        pub fn uponError(self: Self, comptime callback: anytype, args: anytype) UponError(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return step(self, cb.init(callback, args), .upon_error);
        }
        pub fn uponStopped(self: Self, comptime callback: anytype, args: anytype) UponStopped(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return step(self, cb.init(callback, args), .upon_stopped);
        }
        pub fn letError(self: Self, comptime callback: anytype, args: anytype) LetError(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return step(self, cb.init(callback, args), .let_error);
        }
        pub fn letStopped(self: Self, comptime callback: anytype, args: anytype) LetStopped(cb.Resolved(callback, @TypeOf(args)), .{}) {
            return step(self, cb.init(callback, args), .let_stopped);
        }
        pub fn repeat(self: Self) Repeat {
            return step(self, {}, .repeat);
        }
        pub fn repeatUntil(self: Self) RepeatUntil {
            return step(self, {}, .repeat_until);
        }
        pub fn startsOn(self: Self, scheduler: anytype) StartsOn(@TypeOf(scheduler)) {
            return step(self, scheduler, .starts_on);
        }
        pub fn continuesOn(self: Self, scheduler: anytype) ContinuesOn(@TypeOf(scheduler)) {
            return step(self, scheduler, .continues_on);
        }
        pub fn withStopToken(self: Self, token: core.StopToken) WithStopToken {
            return step(self, token, .with_stop_token);
        }
        pub fn retire(self: Self) Retire {
            return step(self, {}, .retire);
        }
        pub fn withTimeout(self: Self, context: anytype, nanoseconds: u64) WithTimeout(@TypeOf(context)) {
            return step(self, TimeoutState(@TypeOf(context)){ .context = context, .nanoseconds = nanoseconds }, .with_timeout);
        }
        pub fn withDeadline(self: Self, context: anytype, deadline: time.Instant) WithDeadline(@TypeOf(context)) {
            return step(self, DeadlineState(@TypeOf(context)){ .context = context, .deadline = deadline }, .with_deadline);
        }
        pub fn bulk(self: Self, count: usize, comptime callback: anytype, args: anytype) Bulk(cb.Resolved(callback, @TypeOf(args)), .{}) {
            const C = cb.Resolved(callback, @TypeOf(args));
            return step(self, BulkState(C){ .count = count, .callback = cb.init(callback, args) }, .bulk);
        }
    };
}

fn BulkState(comptime F: type) type {
    return struct {
        count: usize,
        callback: F,
        pub const Callback = F;
    };
}
fn TimeoutState(comptime Context: type) type {
    return struct {
        context: Context,
        nanoseconds: u64,
        pub const Ctx = Context;
    };
}
fn DeadlineState(comptime Context: type) type {
    return struct {
        context: Context,
        deadline: time.Instant,
        pub const Ctx = Context;
    };
}
fn step(parent: anytype, state: anytype, comptime kind: Kind) Step(@TypeOf(parent), @TypeOf(state), kind) {
    return .{ .inner = .{ .parent = parent, .state = state } };
}
fn Step(comptime Parent: type, comptime State: type, comptime kind: Kind) type {
    return Expression(struct {
        parent: Parent,
        state: State,
        pub const needs_discard = core.senderNeedsDiscard(Parent) or (kind == .let_value and core.senderNeedsDiscard(State));
        pub fn discard(self: *@This()) void {
            core.discardSender(&self.parent);
            if (comptime kind == .let_value) core.discardSender(&self.state);
        }
        pub fn Bound(comptime Input: type) type {
            return Result(Parent.Bound(Input));
        }
        pub fn Applied(comptime S: type) type {
            return Result(@TypeOf(@as(Parent, undefined).call(@as(S, undefined))));
        }
        fn Result(comptime S: type) type {
            return switch (kind) {
                .then => types.Then(S, State, .{}),
                .let_value => types.LetValue(S, State, .{}),
                .upon_error => types.UponError(S, State, .{}),
                .upon_stopped => types.UponStopped(S, State, .{}),
                .let_error => types.LetError(S, State, .{}),
                .let_stopped => types.LetStopped(S, State, .{}),
                .starts_on => types.StartsOn(State, S),
                .continues_on => types.ContinuesOn(S, State),
                .with_stop_token => types.WithStopToken(S),
                .retire => types.Retire(S),
                .with_timeout => time.WithTimeout(State.Ctx, S),
                .with_deadline => time.WithDeadline(State.Ctx, S),
                .bulk => types.Bulk(S, State.Callback, .{}),
                .repeat => types.Repeat(S),
                .repeat_until => types.RepeatUntil(S),
            };
        }
        pub fn bindInput(self: @This(), input: anytype) Bound(@typeInfo(@TypeOf(input)).pointer.child) {
            return self.append(self.parent.bindInput(input));
        }
        pub fn apply(self: @This(), sender: anytype) Applied(@TypeOf(sender)) {
            return self.append(self.parent.call(sender));
        }
        fn append(self: @This(), parent: anytype) Result(@TypeOf(parent)) {
            return switch (kind) {
                .then => parent.then(State, self.state),
                .let_value => if (comptime continuation.kind(State) == .factory)
                    parent.letValue(State, self.state)
                else
                    parent.letValue(self.state, .{}),
                .upon_error => parent.uponError(State, self.state),
                .upon_stopped => parent.uponStopped(State, self.state),
                .let_error => parent.letError(State, self.state),
                .let_stopped => parent.letStopped(State, self.state),
                .starts_on => parent.startsOn(self.state),
                .continues_on => parent.continuesOn(self.state),
                .with_stop_token => parent.withStopToken(self.state),
                .retire => parent.retire(),
                .with_timeout => parent.withTimeout(self.state.context, self.state.nanoseconds),
                .with_deadline => parent.withDeadline(self.state.context, self.state.deadline),
                .bulk => parent.bulk(self.state.count, State.Callback, self.state.callback),
                .repeat => parent.repeat(),
                .repeat_until => parent.repeatUntil(),
            };
        }
    });
}
