//! A fixed tuple of independent steps with one active operation. Save the
//! successful prefix outside the reused slot, or discard it in sequenceLast.
const tuple = @import("../meta/tuple.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const scheduler_contract = @import("../protocol/scheduler.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const sender_contract = @import("../protocol/sender.zig");
const scheduling = @import("../detail/scheduled.zig");
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const alternatives = @import("../detail/alternatives.zig");
const fluent = @import("../execution/sender.zig");
const types = @import("../types.zig");

pub fn Sequence(comptime sender_types: anytype) type {
    return SequenceType(sender_types, true);
}

pub fn SequenceLast(comptime sender_types: anytype) type {
    return SequenceType(sender_types, false);
}

fn SequenceType(comptime sender_types: anytype, comptime collect: bool) type {
    const Senders = tuple.Values(sender_types);
    const fields = @typeInfo(Senders).@"struct";
    const steps = fields.field_types;
    for (steps, fields.field_names) |S, name| {
        if (!sender_contract.isSender(S))
            @compileError("zigexec.sequence: step " ++ name ++ " must be a sender, got " ++ @typeName(S));
    }
    if (steps.len == 0) return types.Just(.{});
    if (steps.len == 1) return fluent.Sender(steps[0]);
    return fluent.Sender(Impl(Senders, collect));
}

// A schedule-only customization may not support the runtime Env.submit ABI.
fn Location(comptime S: type) type {
    if (!scheduler_contract.hasCompletionScheduler(S)) return void;
    const T = scheduler_contract.CompletionScheduler(S);
    return if (scheduler_contract.hasSubmit(T)) T else void;
}

fn Impl(comptime Senders: type, comptime collect: bool) type {
    const fields = @typeInfo(Senders).@"struct";
    const steps = fields.field_types;
    const names = fields.field_names;
    const last = steps.len - 1;
    const Tail = @Tuple(steps[1..]);
    const offsets = blk: {
        var start: [steps.len]usize = undefined;
        var n = 0;
        for (steps, 0..) |S, i| {
            start[i] = n;
            n += @typeInfo(S.Values).@"struct".field_types.len;
        }
        break :blk start;
    };
    const Locations = blk: {
        var locations: [last]type = undefined;
        for (steps[0..last], 0..) |S, i| locations[i] = Location(S);
        break :blk @Tuple(&locations);
    };
    const save = collect and offsets[last] != 0;
    return struct {
        senders: Senders,
        pub const Values = if (save) sender_contract.AllValues(Senders) else steps[last].Values;
        pub const CompletionBehavior = behavior.Routes(Route, topology);
        fn topology(comptime E: type) behavior.Topology {
            // Later steps may inherit a different scheduler. Do not instantiate
            // timing or affinity just to find their topology.
            for (steps, 0..) |S, i| {
                if (behavior.topology(S, if (i == 0) E else void) == .dynamic) return .dynamic;
            }
            return .static;
        }

        fn locationAfter(comptime E: type, comptime i: usize) enum { inherit, capture, clear } {
            const S = steps[i];
            if (lifetime.cleanupMaySuspend(S, E)) return .clear;
            const success = behavior.ChannelOf(S, E, .value);
            if (success.affinity == .same_context or
                (success.affinity == .same_thread and success.timing == .synchronous)) return .inherit;
            return if (Location(S) != void) .capture else .clear;
        }

        fn StepEnv(comptime E: type, comptime i: usize) type {
            if (E == void or i == 0) return E;
            const Previous = StepEnv(E, i - 1);
            return switch (locationAfter(Previous, i - 1)) {
                .inherit => Previous,
                .capture => environment.WithScheduler(E, StartScheduler.Handle(Location(steps[i - 1]))),
                .clear => environment.WithScheduler(E, StartScheduler),
            };
        }

        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            var prefix = behavior.Direct;
            var exits = if (out == .stopped and sender_contract.senderNeedsDiscard(Senders)) behavior.Direct else behavior.Never;
            for (steps, 0..) |S, i| {
                const Inner = StepEnv(E, i);
                const suspends = lifetime.cleanupMaySuspend(S, Inner);
                if (out != .value) {
                    const failure = behavior.Follow(prefix, behavior.ChannelOf(S, Inner, out));
                    exits = behavior.Either(exits, if (suspends) behavior.SuspendPath(failure) else failure);
                }
                prefix = behavior.Follow(prefix, behavior.ChannelOf(S, Inner, .value));
                if (!prefix.reachable or i == last) break;
                if (suspends) prefix = behavior.SuspendPath(prefix);
            }
            return if (out == .value) prefix else exits;
        }
        pub const getCompletionScheduler = if (scheduler_contract.hasCompletionScheduler(steps[last])) lastScheduler else null;
        fn lastScheduler(self: @This()) scheduler_contract.CompletionScheduler(steps[last]) {
            return scheduling.getCompletionScheduler(self.senders[last]);
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                output: if (save) Values else void = undefined,
                locations: Locations = undefined,
                consumed: if (may_consume) bool else void = if (may_consume) false else {},
                first: if (repeated) steps[0] else void = if (repeated) undefined else {},
                pending: Tail = undefined,
                active: ?Storage = null,
                retirement: union {
                    next: Next,
                    failed: lifetime.Consume(Release.Result, Op, failed),
                } = undefined,
                failure: ?receivers.Receiver(Values, R).Failure = null,
                const Op = @This();
                const repeated = receivers.isRepeated(R);
                const may_consume = repeated and sender_contract.senderNeedsDiscard(Senders);
                const Storage = blk: {
                    var ops: [steps.len]type = undefined;
                    for (steps, 0..) |S, i| ops[i] = operation_contract.ChildOf(S, Child(i));
                    break :blk alternatives.Tagged(names, &ops);
                };
                // Success retires only the current step. Its receiver can
                // connect the next step directly without scanning the sequence.
                const Next = blk: {
                    var ops: [last]type = @splat(void);
                    for (steps[0..last], 0..) |S, i| {
                        ops[i] = lifetime.Cleanup(operation_contract.ChildOf(S, Child(i)), Op, Child(i).advance);
                    }
                    break :blk @Union(.auto, null, names[0..last], &ops, &@splat(.{}));
                };

                fn child(self: *Op, comptime i: usize) *operation_contract.ChildOf(steps[i], Child(i)) {
                    return &@field(self.active.?, names[i]);
                }
                fn connect(self: *Op, comptime i: usize, sender: steps[i]) void {
                    self.active = @unionInit(Storage, names[i], undefined);
                    if (comptime i != last and Location(steps[i]) != void)
                        self.locations[i] = scheduling.getCompletionScheduler(sender);
                    receivers.connectChild(self.child(i), sender, Child(i){ .op = self });
                }
                pub fn start(self: *Op) void {
                    if (may_consume and self.active == null) return self.receiver.setStopped();
                    self.child(0).start();
                }

                // Only the first sender is missing from pending. Earlier
                // operations were already retired as their slots were reused.
                pub const reset = if (repeated) resetSteps else null;
                fn resetSteps(self: *Op) if (Release.Result == void) void else Release.Result.Then(restart, .{*Op}) {
                    if (Release.Result != void) return Release.run(self).then(restart, .{self});
                    Release.run(self);
                    self.restart();
                }
                fn restart(self: *Op) void {
                    if (may_consume and self.consumed) {
                        self.active = null;
                        return;
                    }
                    self.failure = null;
                    self.connect(0, self.first);
                }

                // Only the active step and unstarted suffix remain.
                const Children = blk: {
                    var ops: [steps.len]type = undefined;
                    for (steps, 0..) |S, i| ops[last - i] = operation_contract.ChildOf(S, Child(i));
                    break :blk ops;
                };
                const Release = lifetime.Visit(*Op, .deinit, &Children, select);
                fn select(self: *Op, comptime index: usize) ?*Children[index] {
                    const i = last - index;
                    if (self.active == null) return null;
                    const tag: @typeInfo(Storage).@"union".tag_type.? = self.active.?;
                    const active = @backingInt(tag);
                    if (i == active) {
                        inline for (i..last) |j| lifetime.discardSender(&self.pending[j]);
                        return self.child(i);
                    }
                    return null;
                }
                pub const deinit = if (sender_contract.senderNeedsDiscard(Tail) or operation_contract.anyHook(&Children, .deinit)) Release.run else null;
                fn failed(self: *Op) void {
                    self.active = null;
                    if (self.failure) |err| return err.deliver(self.receiver);
                    self.receiver.setStopped();
                }
                // Cleanup may resume elsewhere. Only advertise a predecessor's
                // completion location when it reaches the next start directly.
                fn stepEnv(self: *Op, comptime i: usize) StepEnv(receiver_contract.EnvOf(R), i) {
                    if (i == 0) return self.receiver.getEnv();
                    return switch (comptime locationAfter(StepEnv(receiver_contract.EnvOf(R), i - 1), i - 1)) {
                        .inherit => self.stepEnv(i - 1),
                        .capture => self.receiver.getEnv().withStartScheduler(StartScheduler.capture(&self.locations[i - 1])),
                        .clear => self.receiver.getEnv().withStartScheduler(null),
                    };
                }
                fn Child(comptime i: usize) type {
                    return struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) StepEnv(receiver_contract.EnvOf(R), i) {
                            return self.op.stepEnv(i);
                        }
                        pub fn setValue(self: @This(), result: anytype) void {
                            var values = result catch |err| {
                                self.op.failure = .init(err);
                                self.abort();
                                return;
                            };
                            if (save) {
                                if (i != last) ownership.assertDetached(&values, self.op.child(i));
                                inline for (@typeInfo(steps[i].Values).@"struct".field_types, 0..) |_, j|
                                    self.op.output[offsets[i] + j] = values[j];
                                if (i == last) return self.op.receiver.setValue(self.op.output);
                            } else if (i == last) {
                                return self.op.receiver.setValue(values);
                            } else ownership.discardOwned(&values);
                            self.op.retirement = .{ .next = @unionInit(Next, names[i], .{}) };
                            @field(self.op.retirement.next, names[i]).start(self.op.child(i), self.op);
                        }
                        fn advance(op: *Op) void {
                            op.connect(i + 1, op.pending[i]);
                            op.child(i + 1).start();
                        }
                        pub fn setStopped(self: @This()) void {
                            self.abort();
                        }
                        fn abort(self: @This()) void {
                            // The suffix of output has never been initialized.
                            if (save) {
                                inline for (0..offsets[i]) |j| ownership.discardOwned(&self.op.output[j]);
                            }
                            self.op.retirement = .{ .failed = .{} };
                            self.op.retirement.failed.start(Release.run(self.op), self.op);
                        }
                    };
                }
            };
        }

        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (0..last) |i| out.pending[i] = self.senders[i + 1];
            if (comptime receivers.isRepeated(@TypeOf(receiver))) {
                // A consumed sender cannot be copied back over a retired step.
                if (comptime sender_contract.senderNeedsDiscard(Senders)) {
                    out.consumed = lifetime.transfersResources(self.senders);
                    if (!out.consumed) out.first = self.senders[0];
                } else out.first = self.senders[0];
            }
            out.connect(0, self.senders[0]);
        }
    };
}

fn stepTypes(comptime T: type) []const type {
    if (!tuple.isTuple(T))
        @compileError("zigexec.sequence: expected a tuple of senders");
    return @typeInfo(T).@"struct".field_types;
}

pub fn sequence(senders: anytype) Sequence(stepTypes(@TypeOf(senders))) {
    return make(senders, true);
}

pub fn sequenceLast(senders: anytype) SequenceLast(stepTypes(@TypeOf(senders))) {
    return make(senders, false);
}

fn make(senders: anytype, comptime collect: bool) SequenceType(stepTypes(@TypeOf(senders)), collect) {
    const steps = comptime stepTypes(@TypeOf(senders));
    if (steps.len == 0) return .{ .inner = .{ .payload = .{} } };
    if (steps.len == 1) return fluent.asSender(senders[0]);
    return .{ .inner = .{ .senders = senders } };
}
