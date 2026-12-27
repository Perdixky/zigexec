const behaviour = @import("../detail/completion_behaviour.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const std = @import("std");
const c = @import("../execution/protocol.zig");
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const CancelSlot = @import("../cancellation/slot.zig").Slot;

/// How many rounds that complete synchronously may run on one trampoline frame
/// before the loop hands control back to the trampoline's FIFO. Rounds are
/// always entered through the trampoline; this only bounds how many may nest
/// inside a single `execute` call, so the C stack stays flat however many
/// iterations a chain performs. Tunable for workloads that prefer fewer hops.
var inline_rounds: std.atomic.Value(usize) = .init(16);

pub fn getInlineRounds() usize {
    return inline_rounds.load(.monotonic);
}

pub fn setInlineRounds(rounds: usize) void {
    inline_rounds.store(rounds, .monotonic);
}

/// Keep the child connected between rounds and run its optional reset hook.
/// The receiver environment is forwarded without an iteration scope.
/// The round's task is embedded here instead of connecting a startsOn
/// (trampoline) wrapper, so a round builds no per-round scheduler op.
///
/// A round that completes synchronously is consumed by the `execute` call that
/// started it, so an inline chain pays no per-round trampoline hop. A round
/// that suspends completes later, off the loop's stack. An atomic handshake
/// hands off the response after start and any required cleanup have finished.
/// Inline children with no asynchronous cleanup need no thread handoff.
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
        pub fn Operation(comptime R: type) type {
            const info = behaviour.getCompletionBehaviour(S, c.EnvOf(R));
            // A fixed topology may still have concurrent subscribers. Each
            // registration claims the slot or falls back independently.
            const use_cancel_slot = info.topology == .static and !info.isSynchronous() and
                @hasField(c.EnvOf(R), "cancel_slot") and @FieldType(c.EnvOf(R), "stop_token") != c.NeverStopToken;
            const nested = c.isRepeated(R);
            return struct {
                pub const __zigexec_repeated = true;
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                task: Task = .{ .run = execute },
                child: c.ConnectedChild(S, *Op) = .{},
                cancel_slot: if (use_cancel_slot) CancelSlot else void = if (use_cancel_slot) .{} else {},
                started: StartGuard = .{},
                phase: if (synchronous) void else std.atomic.Value(Phase) = if (synchronous) {} else .init(.starting),
                outcome: Outcome = .initial,
                const Op = @This();
                const Child = c.OperationOf(S, *Op);
                const reset_kind = c.resetKind(Child);
                const synchronous = info.isSynchronous() and c.deinitKind(Child) != .async_cleanup;

                const Phase = enum(u8) { starting, waiting, completed };

                const Outcome = union(enum) {
                    initial,
                    again,
                    value,
                    err: c.TypedReceiver(Values, R).Failure,
                    stopped,
                };

                pub fn reset(self: *Op) void {
                    self.outcome = .initial;
                    if (use_cancel_slot) self.cancel_slot = .{};
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.schedule();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    const env = self.receiver.getEnv();
                    if (comptime use_cancel_slot) return env.withCancelSlot(&self.cancel_slot);
                    if (comptime info.topology == .dynamic and @hasField(c.EnvOf(R), "cancel_slot"))
                        return env.withCancelSlot(null);
                    return env;
                }
                fn schedule(self: *Op) void {
                    (Trampoline{}).submit(&self.task);
                }
                fn resetFinished(self: *Op) void {
                    self.outcome = .initial;
                    self.schedule();
                }

                fn execute(task: *Task) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    // How many rounds this frame may run before resubmitting.
                    // Clamped to at least one so a zero budget still makes
                    // progress rather than spinning through the trampoline.
                    var budget = @max(getInlineRounds(), 1);
                    while (true) {
                        // Stop is observed before every round, including the
                        // first, whose child was connected eagerly and still
                        // needs cleanup.
                        if (self.receiver.getEnv().stop_token.stopRequested()) {
                            self.outcome = .stopped;
                            if (nested) return self.finishDeliver();
                            return self.child.cleanup(c.CleanupContinuation.init(self, finishDeliver));
                        }
                        if (reset_kind != .none and self.outcome == .again) {
                            if (reset_kind == .async_cleanup)
                                return c.resetOperation(&self.child.op, c.CleanupContinuation.init(self, resetFinished));
                            c.resetOperationSync(&self.child.op);
                        }
                        if (!synchronous) self.phase.store(.starting, .monotonic);
                        self.child.start();
                        // The completion thread may destroy self after handoff.
                        if (!synchronous and self.phase.swap(.waiting, .acq_rel) == .starting) return;
                        if (self.outcome != .again) return self.finishDeliver();
                        budget -= 1;
                        if (budget == 0) break;
                    }
                    // Budget exhausted: hand the stack back to the trampoline
                    // rather than growing this one without bound.
                    self.schedule();
                }

                fn finishDeliver(self: *Op) void {
                    if (comptime use_cancel_slot) self.cancel_slot.deinit();
                    switch (self.outcome) {
                        .initial, .again => unreachable,
                        .value => self.receiver.setValue(&.{}),
                        .err => |err| err.deliver(self.receiver),
                        .stopped => self.receiver.setStopped(),
                    }
                }

                fn finishSettle(self: *Op) void {
                    // The second arrival owns the operation. The other thread
                    // must not access it again after the exchange.
                    if (self.phase.swap(.completed, .acq_rel) == .starting) return;
                    if (self.outcome == .again) return self.schedule();
                    self.finishDeliver();
                }

                fn settle(self: *Op, outcome: Outcome) void {
                    self.outcome = outcome;
                    if (synchronous) {
                        if (!nested and outcome != .again) self.child.cleanup(c.CleanupContinuation.noop);
                        return;
                    }
                    // An enclosing loop owns the final cleanup of fixed children.
                    if (nested or outcome == .again) return self.finishSettle();
                    self.child.cleanup(c.CleanupContinuation.init(self, finishSettle));
                }

                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.settle(.{ .err = .init(err) });
                    const done = until and values.*[0];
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
