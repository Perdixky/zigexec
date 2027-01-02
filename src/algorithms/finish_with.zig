//! Join a producer and a consumer, allowing the consumer to finish early.
const std = @import("std");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;

pub fn FinishWith(comptime Input: type, comptime Output: type) type {
    return struct {
        input: Input,
        output: Output,
        pub const Values = Output.Values;

        pub fn Operation(comptime R: type) type {
            const E = environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken);
            // Successful input never claims the result. An input rejection
            // joined by start() cannot overlap the output's later start.
            const failure = behavior.Either(behavior.ChannelOf(Input, E, .err), behavior.ChannelOf(Input, E, .stopped));
            const serial = !failure.reachable or failure.timing == .synchronous or
                (failure.affinity == .same_thread and behavior.affinity(Output, E) == .same_thread);
            return struct {
                receiver: receivers.Receiver(Values, R),
                input: InputOp = .{},
                output: OutputOp = .{},
                bridge: StopBridge(R, 3) = .{},
                retire_input: lifetime.Cleanup(InputOp, Op, finishOne) = .{},
                retire_output: lifetime.Cleanup(OutputOp, Op, finishOne) = .{},
                winner: if (serial) bool else std.atomic.Value(bool) = if (serial) false else .init(false),
                result: receivers.Receiver(Values, R).Pending = undefined,
                const Op = @This();
                const InputOp = child_slots.RetiringChild(Input, Child(true));
                const OutputOp = child_slots.RetiringChild(Output, Child(false));
                const Parts = @Tuple(&.{ *InputOp, *OutputOp });
                pub const deinit = if (operation_contract.hasDeinit(InputOp) or operation_contract.hasDeinit(OutputOp)) releaseChildren else null;
                fn releaseChildren(self: *Op) lifetime.DeinitAllResult(Parts) {
                    return lifetime.cleanupOperations(.{ &self.input, &self.output });
                }

                pub fn reset(self: *Op) lifetime.ResetAllResult(Parts) {
                    self.bridge = .{};
                    if (serial) self.winner = false else self.winner.store(false, .monotonic);
                    return lifetime.resetOperations(.{ &self.input, &self.output });
                }

                pub fn start(self: *Op) void {
                    self.bridge.bindParent(self.receiver.getEnv(), self, cancel);
                    if (self.bridge.token().stopRequested()) {
                        self.result = .stopped;
                        self.retire_input.start(&self.input, self);
                        self.retire_output.start(&self.output, self);
                    } else {
                        self.input.start();
                        self.output.start();
                    }
                    self.finishOne();
                }

                fn claim(self: *Op) bool {
                    if (!serial) return !self.winner.swap(true, .acq_rel);
                    if (self.winner) return false;
                    self.winner = true;
                    return true;
                }

                fn Child(comptime is_input: bool) type {
                    return struct {
                        pub const __zigexec_repeated = receivers.isRepeated(R);
                        op: *Op,
                        pub fn getEnv(self: @This()) E {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), result: anytype) void {
                            var values = result catch |err| return self.retire(.{ .err = .init(err) });
                            if (is_input) ownership.discardOwned(&values) else ownership.assertDetached(&values, &self.op.output);
                            self.retire(if (is_input) null else .{ .value = values });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.retire(.stopped);
                        }
                        fn retire(self: @This(), completion: ?receivers.Receiver(Values, R).Pending) void {
                            const op = self.op;
                            // Signal the other branch before cleanup, which may
                            // be waiting for cancellation of that branch.
                            if (completion) |result| {
                                if (op.claim()) {
                                    op.result = result;
                                    op.bridge.requestStop();
                                } else {
                                    var loser = result;
                                    loser.discardValue();
                                }
                            }
                            if (is_input) op.retire_input.start(&op.input, op) else op.retire_output.start(&op.output, op);
                        }
                    };
                }

                fn cancel(ptr: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    if (self.bridge.forwardStop()) self.finishOne();
                }

                fn finishOne(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.bridge.deinit();
                    if (self.receiver.getEnv().stop_token.stopRequested()) {
                        self.result.discardValue();
                        return self.receiver.setStopped();
                    }
                    self.result.deliver(self.receiver);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            const Op = Operation(@TypeOf(receiver));
            out.* = .{ .receiver = .init(receiver) };
            out.input.connect(self.input, Op.Child(true){ .op = out });
            out.output.connect(self.output, Op.Child(false){ .op = out });
        }
    };
}
