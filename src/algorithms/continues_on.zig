const safety = @import("builtin").optimize.runtimeSafety();
const ownership = @import("../execution/ownership.zig");
const scheduled = @import("../detail/scheduled.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const scheduler_contract = @import("../protocol/scheduler.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
pub fn ContinuesOn(comptime S: type, comptime Scheduler: type) type {
    return Transfer(S, Scheduler, false, false);
}

pub fn Transfer(comptime S: type, comptime Scheduler: type, comptime shield: bool, comptime use_submit: bool) type {
    // Only the built-in scheduler reduces to a stop check. A custom
    // synchronous scheduler may still reject work or change context.
    const Base = if (@typeInfo(Scheduler) == .pointer) @typeInfo(Scheduler).pointer.child else Scheduler;
    const inline_hop = Base == @import("../schedulers/inline.zig").InlineScheduler;
    const ScheduledSender = if (use_submit) scheduled.Schedule(Scheduler) else scheduler_contract.ScheduleOf(Scheduler);
    return struct {
        sender: S,
        scheduler: Scheduler,
        pub const Values = S.Values;
        fn HopEnv(comptime E: type) type {
            const Masked = environment.WithScheduler(E, @import("../schedulers/start_scheduler.zig"));
            return if (shield) environment.WithToken(Masked, tokens.NeverStopToken) else Masked;
        }
        fn topology(comptime E: type) behavior.Topology {
            return if (behavior.topology(S, E) == .dynamic) .dynamic else behavior.topology(ScheduledSender, HopEnv(E));
        }
        pub const CompletionBehavior = behavior.Routes(Route, topology);
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            // A successful hop replays the saved result. Rejection and stop
            // replace it regardless of the channel that started the hop.
            const replay = behavior.Follow(behavior.ChannelOf(S, E, out), behavior.ChannelOf(ScheduledSender, HopEnv(E), .value));
            if (out == .value) return replay;
            return behavior.Either(replay, behavior.Follow(behavior.All(S, E), behavior.ChannelOf(ScheduledSender, HopEnv(E), out)));
        }
        const Self = @This();
        pub fn getCompletionScheduler(self: Self) Scheduler {
            return self.scheduler;
        }
        pub fn Operation(comptime R: type) type {
            if (inline_hop) return struct {
                child: operation_contract.ChildOf(S, Target) = undefined,
                const Op = @This();
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;
                pub fn start(self: *Op) void {
                    self.child.start();
                }

                // The child's receiver can do the poll itself. Only the
                // safety check needs a pointer back to the operation.
                const Target = struct {
                    receiver: receivers.Receiver(Values, R),
                    op: if (safety) *Op else void,
                    pub const __zigexec_repeated = receivers.isRepeated(R);
                    pub fn getEnv(self: @This()) receiver_contract.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), result: anytype) void {
                        if (safety) {
                            if (result) |values| ownership.assertDetached(&values, &self.op.child) else |_| {}
                        }
                        if (comptime !shield and @FieldType(receiver_contract.EnvOf(R), "stop_token") != tokens.NeverStopToken) {
                            if (self.getEnv().stop_token.stopRequested()) {
                                var values = result catch return self.receiver.setStopped();
                                ownership.discardOwned(&values);
                                return self.receiver.setStopped();
                            }
                        }
                        self.receiver.setValue(result);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.receiver.setStopped();
                    }
                };
            };
            return struct {
                receiver: receivers.Receiver(Values, R),
                slot: Slot = .{ .child = undefined },
                transfer: TransferOp = undefined,
                const Op = @This();
                const TransferOp = operation_contract.ChildOf(ScheduledSender, TransferReceiver);
                const ChildOp = operation_contract.ChildOf(S, *Op);
                const joined = behavior.timing(ScheduledSender, HopEnv(receiver_contract.EnvOf(R))) == .synchronous;
                const Pending = receivers.Receiver(Values, R).Pending;
                const Slot = @import("../execution/child_slot.zig").Handoff(ChildOp, if (joined) *Pending else Pending, __zigexec_repeated);
                const Parts = @Tuple(&.{ *TransferOp, *Slot });
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = if (operation_contract.hasDeinit(TransferOp) or operation_contract.hasDeinit(Slot)) releaseChildren else null;
                pub const reset = if (operation_contract.hasReset(TransferOp) or operation_contract.hasReset(Slot)) resetChildren else null;
                fn releaseChildren(self: *Op) lifetime.DeinitAllResult(Parts) {
                    return lifetime.cleanupOperations(.{ &self.transfer, &self.slot });
                }
                fn resetChildren(self: *Op) lifetime.ResetAllResult(Parts) {
                    return lifetime.resetOperations(.{ &self.transfer, &self.slot });
                }

                const TransferReceiver = struct {
                    pub const __zigexec_repeated = receivers.isRepeated(R);
                    op: *Op,
                    pub fn getEnv(self: @This()) HopEnv(receiver_contract.EnvOf(R)) {
                        // Upstream can finish on a different resource. The outer
                        // start scheduler describes the child, not this hop (LWG 4658).
                        const env = self.op.receiver.getEnv().withStartScheduler(null);
                        return if (shield) env.withStopToken(tokens.NeverStopToken{}) else env;
                    }
                    pub fn setValue(self: @This(), outcome: anytype) void {
                        _ = outcome catch |e| {
                            self.op.slot.result.discardValue();
                            self.op.receiver.setValue(e);
                            return;
                        };
                        self.op.slot.result.deliver(self.op.receiver);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.slot.result.discardValue();
                        self.op.receiver.setStopped();
                    }
                };
                pub fn start(self: *Op) void {
                    self.slot.child.start();
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn forward(self: *Op, result: Pending) void {
                    if (joined) {
                        // Delivery (including rejection) finishes before start returns,
                        // even if the scheduler runs the callback on another thread.
                        var pending = result;
                        self.slot.save(&pending);
                        return self.transfer.start();
                    }
                    self.slot.save(result);
                    self.transfer.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.forward(.{ .err = .init(err) });
                    ownership.assertDetached(&values, &self.slot.child);
                    self.forward(.{ .value = values });
                }
                pub fn setStopped(self: *Op) void {
                    self.forward(.stopped);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            if (inline_hop) {
                const Target = Operation(@TypeOf(receiver)).Target;
                return receivers.connectChild(&out.child, self.sender, Target{ .receiver = .init(receiver), .op = if (safety) out else {} });
            }
            out.* = .{ .receiver = .init(receiver) };
            receivers.connectChild(&out.slot.child, self.sender, out);
            const hop = if (use_submit) scheduled.schedule(self.scheduler) else self.scheduler.schedule();
            receivers.connectChild(&out.transfer, hop, Operation(@TypeOf(receiver)).TransferReceiver{ .op = out });
        }
    };
}

pub fn continuesOn(sender: anytype, scheduler: anytype) ContinuesOn(@TypeOf(sender), @TypeOf(scheduler)) {
    return .{ .sender = sender, .scheduler = scheduler };
}
