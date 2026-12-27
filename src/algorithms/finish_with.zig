//! Join a producer and a consumer, allowing the consumer to finish early.
const std = @import("std");
const core = @import("../execution/protocol.zig");
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;

pub fn FinishWith(comptime Input: type, comptime Output: type) type {
    if (@import("../execution/borrowed_result.zig").contains(Output.Values))
        @compileError("zigexec.finishWith: output success values must survive output cleanup");
    return struct {
        input: Input,
        output: Output,
        pub const Values = Output.Values;

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{ "input", "output" };
                deinit_state: core.DeinitStorage(.{ core.RetiringChild(Input, Child(true)), core.RetiringChild(Output, Child(false)) }) = .{},
                receiver: core.TypedReceiver(Values, R),
                input: core.RetiringChild(Input, Child(true)) = .{},
                output: core.RetiringChild(Output, Child(false)) = .{},
                bridge: StopBridge(R, 3) = .{},
                winner: std.atomic.Value(bool) = .init(false),
                result: core.TypedReceiver(Values, R).Pending(false) = undefined,
                const Op = @This();

                pub fn reset(self: *Op) void {
                    self.bridge = .{};
                    self.winner.store(false, .monotonic);
                }

                pub fn start(self: *Op) void {
                    self.bridge.bindParent(self.receiver.getEnv(), self, cancel);
                    if (self.bridge.token().stopRequested()) {
                        self.result = .stopped;
                        const done = core.CleanupContinuation.init(self, finishOne);
                        self.input.retire(done);
                        self.output.retire(done);
                    } else {
                        self.input.start();
                        self.output.start();
                    }
                    self.finishOne();
                }

                fn Child(comptime is_input: bool) type {
                    return struct {
                        pub const __zigexec_repeated = core.isRepeated(R);
                        op: *Op,
                        pub fn getEnv(self: @This()) core.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), result: anytype) void {
                            const values = result catch |err| return self.retire(.{ .err = .init(err) });
                            if (is_input) core.discardOwned(values);
                            self.retire(if (is_input) null else .{ .value = core.moveValue(values) });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.retire(.stopped);
                        }
                        fn retire(self: @This(), completion: ?core.TypedReceiver(Values, R).Pending(false)) void {
                            const op = self.op;
                            // Signal the other branch before cleanup, which may
                            // be waiting for cancellation of that branch.
                            if (completion) |result| {
                                if (!op.winner.swap(true, .acq_rel)) {
                                    op.result = result;
                                    op.bridge.requestStop();
                                } else {
                                    var loser = result;
                                    loser.discardValue();
                                }
                            }
                            const retired = core.CleanupContinuation.init(op, finishOne);
                            if (is_input) op.input.retire(retired) else op.output.retire(retired);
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
