//! Deferred expression graph. Runtime captures are stored by value, while the
//! graph and callbacks are types. Binding supplies the nearest letValue input.
const ex = @import("../root.zig");
const init = @import("../callbacks/init.zig").init;
const continuation = @import("../algorithms/let_value.zig");
const Kind = enum { then, let_value, upon_error, upon_stopped, let_error, let_stopped, starts_on, continues_on, with_stop_token, bulk, repeat, repeat_until };

pub fn Expression(comptime Impl: type) type {
    return struct {
        inner: Impl,
        pub const __zigexec_expression = true;
        const Self = @This();
        pub fn Bound(comptime Input: type) type {
            return Impl.Bound(Input);
        }
        pub const BindInput = Bound;
        /// Apply this pipeline as a sender adaptor closure, e.g. to a sequence item.
        pub fn call(self: Self, sender: anytype) Impl.Applied(@TypeOf(sender)) {
            return self.inner.apply(sender);
        }
        pub fn bindInput(self: Self, input: anytype) BindInput(@typeInfo(@TypeOf(input)).pointer.child) {
            return self.inner.bindInput(input);
        }

        pub fn Then(comptime Callback: type) type {
            return Step(Self, Callback, .then);
        }
        pub fn LetValue(comptime Target: type) type {
            return Step(Self, Target, .let_value);
        }
        pub fn UponError(comptime Callback: type) type {
            return Step(Self, Callback, .upon_error);
        }
        pub fn UponStopped(comptime Callback: type) type {
            return Step(Self, Callback, .upon_stopped);
        }
        pub fn LetError(comptime Callback: type) type {
            return Step(Self, Callback, .let_error);
        }
        pub fn LetStopped(comptime Callback: type) type {
            return Step(Self, Callback, .let_stopped);
        }
        pub fn StartsOn(comptime Scheduler: type) type {
            return Step(Self, Scheduler, .starts_on);
        }
        pub fn ContinuesOn(comptime Scheduler: type) type {
            return Step(Self, Scheduler, .continues_on);
        }
        pub fn Bulk(comptime Callback: type) type {
            return Step(Self, BulkState(Callback), .bulk);
        }
        pub fn WithStopToken() type {
            return Step(Self, ex.StopToken, .with_stop_token);
        }
        pub fn Repeat() type {
            return Step(Self, void, .repeat);
        }
        pub fn RepeatUntil() type {
            return Step(Self, void, .repeat_until);
        }
        pub const RepeatEffect = Repeat;
        pub const RepeatEffectUntil = RepeatUntil;

        pub fn then(self: Self, comptime Callback: type, args: anytype) Then(Callback) {
            return step(self, init(Callback, args), .then);
        }
        pub fn letValue(self: Self, target: anytype, args: anytype) LetValue(if (@TypeOf(target) == type) target else @TypeOf(target)) {
            return step(self, continuation.capture(target, args), .let_value);
        }
        pub fn uponError(self: Self, comptime Callback: type, args: anytype) UponError(Callback) {
            return step(self, init(Callback, args), .upon_error);
        }
        pub fn uponStopped(self: Self, comptime Callback: type, args: anytype) UponStopped(Callback) {
            return step(self, init(Callback, args), .upon_stopped);
        }
        pub fn letError(self: Self, comptime Callback: type, args: anytype) LetError(Callback) {
            return step(self, init(Callback, args), .let_error);
        }
        pub fn letStopped(self: Self, comptime Callback: type, args: anytype) LetStopped(Callback) {
            return step(self, init(Callback, args), .let_stopped);
        }
        /// Compatibility aliases; prefer repeat / repeatUntil.
        pub const repeatEffect = repeat;
        pub const repeatEffectUntil = repeatUntil;
        pub fn repeat(self: Self) Repeat() {
            return step(self, {}, .repeat);
        }
        pub fn repeatUntil(self: Self) RepeatUntil() {
            return step(self, {}, .repeat_until);
        }
        pub fn startsOn(self: Self, scheduler: anytype) StartsOn(@TypeOf(scheduler)) {
            return step(self, scheduler, .starts_on);
        }
        pub fn continuesOn(self: Self, scheduler: anytype) ContinuesOn(@TypeOf(scheduler)) {
            return step(self, scheduler, .continues_on);
        }
        pub fn withStopToken(self: Self, token: ex.StopToken) WithStopToken() {
            return step(self, token, .with_stop_token);
        }
        pub fn bulk(self: Self, count: usize, comptime Callback: type, args: anytype) Bulk(Callback) {
            return step(self, BulkState(Callback){ .count = count, .callback = init(Callback, args) }, .bulk);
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
fn step(parent: anytype, state: anytype, comptime kind: Kind) Step(@TypeOf(parent), @TypeOf(state), kind) {
    return .{ .inner = .{ .parent = parent, .state = state } };
}
fn Step(comptime Parent: type, comptime State: type, comptime kind: Kind) type {
    return Expression(struct {
        parent: Parent,
        state: State,
        pub fn Bound(comptime Input: type) type {
            return Result(Parent.Bound(Input));
        }
        pub fn Applied(comptime S: type) type {
            return Result(@TypeOf(@as(Parent, undefined).call(@as(S, undefined))));
        }
        fn Result(comptime S: type) type {
            return switch (kind) {
                .then => ex.Then(S, State),
                .let_value => ex.LetValue(S, State),
                .upon_error => ex.UponError(S, State),
                .upon_stopped => ex.UponStopped(S, State),
                .let_error => ex.LetError(S, State),
                .let_stopped => ex.LetStopped(S, State),
                .starts_on => ex.StartsOn(State, S),
                .continues_on => ex.ContinuesOn(S, State),
                .with_stop_token => ex.WithStopToken(S),
                .bulk => ex.Bulk(S, State.Callback),
                .repeat => ex.Repeat(S),
                .repeat_until => ex.RepeatUntil(S),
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
                .bulk => parent.bulk(self.state.count, State.Callback, self.state.callback),
                .repeat => parent.repeat(),
                .repeat_until => parent.repeatUntil(),
            };
        }
    });
}
