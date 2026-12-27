//! A fixed tuple of independent steps with one active operation. Save the
//! successful prefix outside the reused slot, or discard it in sequenceLast.
//! Steps lending values to the result use stable slots until outer cleanup.
const behaviour = @import("../detail/completion_behaviour.zig");
const values_traits = @import("../execution/value_traits.zig");
const c = @import("../execution/protocol.zig");
const scheduling = @import("../detail/scheduled.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const alternatives = @import("../detail/alternatives.zig");
const types = @import("../types.zig");

pub fn Sequence(comptime sender_types: anytype) type {
    return SequenceType(sender_types, true);
}

pub fn SequenceLast(comptime sender_types: anytype) type {
    return SequenceType(sender_types, false);
}

fn SequenceType(comptime sender_types: anytype, comptime collect: bool) type {
    const Senders = @import("../meta.zig").Values(sender_types);
    const fields = @typeInfo(Senders).@"struct";
    const steps = fields.field_types;
    for (steps, fields.field_names) |S, name| {
        if (!diagnostics.isSender(S))
            @compileError("zigexec.sequence: step " ++ name ++ " must be a sender, got " ++ @typeName(S));
    }
    if (steps.len == 0) return types.Just(.{});
    if (steps.len == 1) return types.Sender(steps[0]);
    return types.Sender(Impl(Senders, collect));
}

// A schedule-only customization may not support the runtime Env.submit ABI.
fn Location(comptime S: type) type {
    if (!scheduling.hasCompletionScheduler(S)) return void;
    const T = scheduling.CompletionScheduler(S);
    const Base = if (@typeInfo(T) == .pointer) @typeInfo(T).pointer.child else T;
    return switch (@typeInfo(Base)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => if (@hasDecl(Base, "submit")) T else void,
        else => void,
    };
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
    const retained = blk: {
        var keep: [steps.len]bool = @splat(false);
        if (collect) {
            for (steps[0..last], 0..) |S, i| keep[i] = values_traits.borrowsOperation(S.Values);
        }
        break :blk keep;
    };
    const Locations = blk: {
        var locations: [last]type = undefined;
        for (steps[0..last], 0..) |S, i| locations[i] = Location(S);
        break :blk @Tuple(&locations);
    };
    const save = collect and offsets[last] != 0;
    return struct {
        senders: Senders,
        pub const Values = if (save) @import("../detail/tuple.zig").AllValues(Senders) else steps[last].Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            const result = behaviour.chain(steps, E);
            if (!result.isSynchronous() and result.affinity == .unknown) return result;
            // An intermediate operation may retire asynchronously before the
            // next step can start. Only propagate through cleanup-free chains.
            if (E == void) {
                if (needsCleanupIn(c.Env) or needsCleanupIn(c.UnstoppableEnv)) return result.afterCleanup();
            } else if (needsCleanupIn(E)) return result.afterCleanup();
            return result;
        }
        fn needsCleanupIn(comptime E: type) bool {
            const Probe = struct {
                pub fn getEnv(_: *@This()) E {
                    unreachable;
                }
            };
            return Operation(*Probe).needs_cleanup;
        }

        pub const __zigexec_known_scheduler = scheduling.hasCompletionScheduler(steps[last]);
        pub fn getCompletionScheduler(self: @This()) scheduling.CompletionScheduler(steps[last]) {
            return scheduling.getCompletionScheduler(self.senders[last]);
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: c.TypedReceiver(Values, R),
                output: if (save) Values else void = undefined,
                locations: Locations = undefined,
                consumed: if (may_consume) bool else void = if (may_consume) false else {},
                first: if (repeated) steps[0] else void = if (repeated) undefined else {},
                reset_after: if (repeated and needs_cleanup) c.CleanupContinuation else void = if (repeated and needs_cleanup) .noop else {},
                pending: Tail = undefined,
                active: ?Storage = null,
                pinned: Pinned = undefined,
                after: if (has_retained_cleanup) c.CleanupContinuation else void = undefined,
                failure: ?c.TypedReceiver(Values, R).Failure = null,
                started: StartGuard = .{},
                const Op = @This();
                const repeated = c.isRepeated(R);
                const may_consume = repeated and c.senderNeedsDiscard(Senders);
                const Pinned = blk: {
                    var ops: [steps.len]type = @splat(void);
                    for (steps, 0..) |S, i| {
                        if (retained[i]) ops[i] = c.OperationOf(S, Child(i));
                    }
                    break :blk @Tuple(&ops);
                };
                const Storage = blk: {
                    var ops: [steps.len]type = undefined;
                    for (steps, 0..) |S, i| ops[i] = if (retained[i]) void else c.OperationOf(S, Child(i));
                    break :blk alternatives.Tagged(names, &ops);
                };
                const has_retained_cleanup = previous(last) != null;
                // Each step consumes its pending sender and replaces the active op.
                pub const needs_cleanup = c.senderNeedsDiscard(Tail) or has_retained_cleanup or alternatives.needsCleanup(Storage);

                fn child(self: *Op, comptime i: usize) *c.OperationOf(steps[i], Child(i)) {
                    return if (retained[i]) &self.pinned[i] else &@field(self.active.?, names[i]);
                }
                fn connect(self: *Op, comptime i: usize, sender: steps[i]) void {
                    self.active = @unionInit(Storage, names[i], undefined);
                    if (comptime i != last and Location(steps[i]) != void)
                        self.locations[i] = scheduling.getCompletionScheduler(sender);
                    c.connectChild(self.child(i), sender, Child(i){ .op = self });
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (may_consume and self.active == null) return self.receiver.setStopped();
                    self.child(0).start();
                }

                // Only the first sender is missing from pending. Earlier
                // operations were already retired as their slots were reused.
                pub const reset = if (needs_cleanup) resetAsync else restart;
                fn resetAsync(self: *Op, after: c.CleanupContinuation) void {
                    self.reset_after = after;
                    self.deinitAsync(c.CleanupContinuation.init(self, retired));
                }
                fn retired(self: *Op) void {
                    const after = self.reset_after;
                    self.restart();
                    after.run();
                }
                fn restart(self: *Op) void {
                    if (may_consume and self.consumed) {
                        self.active = null;
                        return;
                    }
                    self.failure = null;
                    self.connect(0, self.first);
                }

                // The active index is also the initialization boundary. Only
                // earlier *retained* children are still live. Retire in reverse
                // order, chaining asynchronous cleanups before notifying anyone.
                fn previous(comptime end: usize) ?usize {
                    var i = end;
                    while (i > 0) {
                        i -= 1;
                        if (retained[i] and c.needsCleanup(c.OperationOf(steps[i], Child(i)))) return i;
                    }
                    return null;
                }
                fn retire(self: *Op, comptime i: usize) void {
                    const prev = comptime previous(i);
                    if (prev) |j| {
                        const Resume = struct {
                            fn run(op: *Op) void {
                                op.retire(j);
                            }
                        };
                        c.cleanupOperation(self.child(i), c.CleanupContinuation.init(self, Resume.run));
                    } else c.cleanupOperation(self.child(i), self.after);
                }
                pub fn deinitAsync(self: *Op, after: anytype) void {
                    if (self.active == null) return after.run();
                    switch (self.active.?) {
                        inline else => |_, tag| {
                            const i = @backingInt(tag);
                            inline for (i..last) |j| c.discardSender(&self.pending[j]);
                            if (comptime previous(i) == null) return c.cleanupOperation(self.child(i), after);
                            self.after = c.CleanupContinuation.fromValue(after);
                            self.retire(i);
                        },
                    }
                }
                fn failed(self: *Op) void {
                    self.active = null;
                    if (self.failure) |err| return err.deliver(self.receiver);
                    self.receiver.setStopped();
                }
                // Cleanup may resume elsewhere. Only advertise a predecessor's
                // completion location when it reaches the next start directly.
                fn stepEnv(self: *Op, comptime i: usize) c.EnvOf(R) {
                    if (i == 0) return self.receiver.getEnv();
                    const S = steps[i - 1];
                    const cleaned = comptime !retained[i - 1] and c.needsCleanup(c.OperationOf(S, Child(i - 1)));
                    if (comptime !cleaned and behaviour.getCompletionBehaviour(S, c.EnvOf(R)).preservesContext()) return self.stepEnv(i - 1);
                    var env = self.receiver.getEnv();
                    env.start_scheduler = if (!cleaned and Location(S) != void)
                        StartScheduler.init(if (@typeInfo(Location(S)) == .pointer) self.locations[i - 1] else &self.locations[i - 1])
                    else
                        null;
                    return env;
                }
                fn Child(comptime i: usize) type {
                    return struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) c.EnvOf(R) {
                            return self.op.stepEnv(i);
                        }
                        pub fn setValue(self: @This(), result: anytype) void {
                            const values = result catch |err| {
                                self.op.failure = .init(err);
                                self.abort();
                                return;
                            };
                            if (save) {
                                if (!retained[i] and i != last) values_traits.assertDetached(values, self.op.child(i));
                                inline for (@typeInfo(steps[i].Values).@"struct".field_types, 0..) |_, j|
                                    self.op.output[offsets[i] + j] = c.moveValue(&values[j]);
                                if (i == last) return self.op.receiver.setValue(&self.op.output);
                            } else if (i == last) {
                                return self.op.receiver.setValue(values);
                            } else c.discardOwned(values);
                            if (retained[i]) return advance(self.op);
                            c.cleanupOperation(self.op.child(i), c.CleanupContinuation.init(self.op, advance));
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
                                inline for (0..offsets[i]) |j| c.discardOwned(&self.op.output[j]);
                            }
                            self.op.deinitAsync(c.CleanupContinuation.init(self.op, failed));
                        }
                    };
                }
            };
        }

        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (0..last) |i| out.pending[i] = self.senders[i + 1];
            if (comptime c.isRepeated(@TypeOf(receiver))) {
                // A consumed sender cannot be copied back over a retired step.
                if (comptime c.senderNeedsDiscard(Senders)) {
                    out.consumed = c.transfersResources(self.senders);
                    if (!out.consumed) out.first = self.senders[0];
                } else out.first = self.senders[0];
            }
            out.connect(0, self.senders[0]);
        }
    };
}

fn stepTypes(comptime T: type) []const type {
    if (@typeInfo(T) != .@"struct" or !@typeInfo(T).@"struct".is_tuple)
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
    if (steps.len == 1) return @import("../execution/sender.zig").asSender(senders[0]);
    return .{ .inner = .{ .senders = senders } };
}
