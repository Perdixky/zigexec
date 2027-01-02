const std = @import("std");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const CancelSlot = @import("../cancellation/slot.zig").Slot;

/// Rounds that may complete inline share a bounded trampoline frame.
/// Async success paths with synchronous reset bypass the trampoline.
var inline_rounds: std.atomic.Value(usize) = .init(16);

pub fn getInlineRounds() usize {
    return inline_rounds.load(.monotonic);
}

pub fn setInlineRounds(rounds: usize) void {
    inline_rounds.store(rounds, .monotonic);
}

/// Keep the child connected between rounds and run its optional reset hook.
/// The receiver environment is forwarded without an iteration scope.
/// Only a successful completion can lead to another iteration. An early
/// worker completion hands ownership back to the start loop, which advances
/// without recursion. A late completion starts the next round itself.
pub fn Repeat(comptime S: type, comptime until: bool) type {
    const fields = @typeInfo(S.Values).@"struct".field_types;
    if (until) {
        if (fields.len != 1 or fields[0] != bool)
            @compileError("zigexec.repeatUntil: expected one bool completion value; true finishes, false repeats");
    } else if (fields.len != 0)
        @compileError("zigexec.repeat: expected an empty completion tuple; use then to discard values");

    return struct {
        sender: S,
        pub const Values = @Tuple(&.{});
        const Self = @This();
        pub const CompletionBehavior = behavior.Routes(Route, behavior.Topology.static);

        fn afterStart(comptime E: type) bool {
            return switch (behavior.timing(S, E)) {
                .deferred => true,
                .asynchronous => behavior.affinity(S, E) == .same_thread,
                else => false,
            };
        }

        fn bypassTrampoline(comptime E: type, comptime Child: type) bool {
            // A reset sender can itself complete inline and reenter the loop.
            const success = behavior.ChannelOf(S, E, .value);
            return (success.timing == .asynchronous or success.timing == .deferred) and
                lifetime.ResetResult(Child) == void;
        }

        fn Route(comptime E: type, comptime ch: behavior.Channel) type {
            const pre_stop = ch == .stopped and (E == void or @FieldType(E, "stop_token") != tokens.NeverStopToken);
            if (ch == .value and !until) return behavior.Never;
            if (!pre_stop and !behavior.ChannelOf(S, E, ch).reachable) return behavior.Never;
            if (E == void) return behavior.Unknown;
            return struct {
                const Child = operation_contract.OperationOf(S, *lifetime.LifecycleProbe(E, true));
                pub const timing: behavior.Timing = if (!pre_stop and afterStart(E) and bypassTrampoline(E, Child)) .asynchronous else .unknown;
                pub const affinity: behavior.Affinity = if ((behavior.timing(S, E) == .synchronous or behavior.affinity(S, E) == .same_thread) and
                    lifetime.ResetResult(Child) == void and lifetime.DeinitResult(Child) == void) .same_thread else .unknown;
            };
        }

        pub fn Operation(comptime R: type) type {
            const E = receiver_contract.EnvOf(R);
            const child_synchronous = behavior.timing(S, E) == .synchronous;
            const late = afterStart(E);
            const child_topology = behavior.topology(S, E);
            // A fixed topology may still have concurrent subscribers. Each
            // registration claims the slot or falls back independently.
            const use_cancel_slot = child_topology == .static and !child_synchronous and
                @hasField(E, "cancel_slot") and @FieldType(E, "stop_token") != tokens.NeverStopToken;
            const nested = receivers.isRepeated(R);
            return struct {
                pub const __zigexec_repeated = true;
                receiver: receivers.Receiver(Values, R),
                task: if (direct) void else Task = if (direct) {} else .{ .run = execute },
                child: Slot = .{},
                cancel_slot: if (use_cancel_slot) CancelSlot else void = if (use_cancel_slot) .{} else {},
                phase: if (handoff) std.atomic.Value(Phase) else void = if (handoff) .init(.starting) else {},
                outcome: Outcome = .initial,
                failure: if (can_fail) receivers.Receiver(Values, R).Failure else void = undefined,
                // A new round starts only after the previous reset completes.
                // Final retirement and reset can therefore share this slot.
                lifecycle: union {
                    reset: lifetime.Driver(Slot, .reset, Op, resetFinished),
                    cancel: lifetime.Cleanup(Slot, Op, finishDeliver),
                    settle: lifetime.Cleanup(Slot, Op, finishSettle),
                } = undefined,
                const Op = @This();
                const Slot = child_slots.ConnectedChild(S, *Op);
                const Child = Slot.Operation;
                pub const deinit = lifetime.ForwardChild(Op).deinit;

                const direct = bypassTrampoline(E, Child);
                const synchronous = child_synchronous and (nested or lifetime.DeinitResult(Child) == void);
                // If a worker can complete before start returns, wait for
                // both parties before reusing or releasing the operation.
                const handoff = !late and !synchronous;

                const Phase = enum(u8) { starting, waiting, completed };

                const can_fail = behavior.ChannelOf(S, E, .err).reachable;
                const Outcome = enum(u8) { again, value, initial, err, stopped };

                pub fn reset(self: *Op) lifetime.ResetResult(Slot) {
                    self.outcome = .initial;
                    if (use_cancel_slot) self.cancel_slot = .{};
                    return lifetime.resetOperation(&self.child);
                }

                pub fn start(self: *Op) void {
                    self.schedule();
                }
                pub fn getEnv(self: *Op) E {
                    const env = self.receiver.getEnv();
                    if (comptime use_cancel_slot) return env.withCancelSlot(&self.cancel_slot);
                    if (comptime child_topology == .dynamic and @hasField(E, "cancel_slot"))
                        return env.withCancelSlot(null);
                    return env;
                }
                fn schedule(self: *Op) void {
                    if (direct) return self.run();
                    (Trampoline{}).submit(&self.task);
                }
                fn resetFinished(self: *Op) void {
                    self.outcome = .initial;
                    self.schedule();
                }

                fn execute(task: *Task) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    self.run();
                }

                fn run(self: *Op) void {
                    var budget = if (direct) {} else @max(getInlineRounds(), 1);
                    while (true) {
                        // Stop is observed before every round, including the
                        // first, whose child was connected eagerly and still
                        // needs cleanup.
                        if (self.receiver.getEnv().stop_token.stopRequested()) {
                            self.outcome = .stopped;
                            if (nested) return self.finishDeliver();
                            self.lifecycle = .{ .cancel = .{} };
                            return self.lifecycle.cancel.start(&self.child, self);
                        }
                        if (self.outcome == .again) {
                            if (lifetime.ResetResult(Child) != void) {
                                self.lifecycle = .{ .reset = .{} };
                                return self.lifecycle.reset.start(&self.child, self);
                            }
                            lifetime.resetOperation(&self.child.op);
                        }
                        // A guaranteed late callback owns the next round.
                        if (late) return self.child.start();
                        if (!child_synchronous) self.phase.store(.starting, .monotonic);
                        self.child.start();
                        // Synchronous children can suspend only on final cleanup.
                        // The callback may destroy self once we publish .waiting.
                        if (handoff and (!child_synchronous or self.outcome != .again) and
                            self.phase.swap(.waiting, .acq_rel) == .starting) return;
                        if (self.outcome != .again) return self.finishDeliver();
                        if (!direct) {
                            budget -= 1;
                            if (budget == 0) return self.schedule();
                        }
                    }
                }

                fn finishDeliver(self: *Op) void {
                    if (comptime use_cancel_slot) self.cancel_slot.deinit();
                    switch (self.outcome) {
                        .initial, .again => unreachable,
                        .value => self.receiver.setValue(.{}),
                        .err => if (can_fail) self.failure.deliver(self.receiver) else unreachable,
                        .stopped => self.receiver.setStopped(),
                    }
                }

                fn finishSettle(self: *Op) void {
                    // The second arrival owns the operation. The other thread
                    // must not access it again after the exchange.
                    if (handoff and self.phase.swap(.completed, .acq_rel) == .starting) return;
                    if (self.outcome == .again) return self.schedule();
                    self.finishDeliver();
                }

                fn settle(self: *Op, outcome: Outcome) void {
                    self.outcome = outcome;
                    if (synchronous) {
                        if (!nested and outcome != .again) lifetime.cleanupOperation(&self.child);
                        return;
                    }
                    if (child_synchronous) {
                        if (outcome == .again) return;
                        self.phase.store(.starting, .monotonic);
                    }
                    // An enclosing loop owns the final cleanup of fixed children.
                    if (nested or outcome == .again) return self.finishSettle();
                    self.lifecycle = .{ .settle = .{} };
                    self.lifecycle.settle.start(&self.child, self);
                }

                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| {
                        if (!can_fail) unreachable;
                        self.failure = .init(err);
                        return self.settle(.err);
                    };
                    const done = until and values[0];
                    self.settle(if (done) .value else .again);
                }
                pub fn setStopped(self: *Op) void {
                    self.settle(.stopped);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, r: anytype) void {
            // Like stdexec, the first child is connected with the repeat itself.
            out.* = .{ .receiver = .init(r) };
            out.child.connect(self.sender, out);
        }
    };
}
