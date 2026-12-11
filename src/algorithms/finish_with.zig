//! Join a producer and a consumer, allowing the consumer to finish early.
const std = @import("std");
const core = @import("../execution/protocol.zig");
const traits = @import("../detail/completion_traits.zig");
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;

pub fn FinishWith(comptime Input: type, comptime Output: type) type {
    if (@import("../execution/borrowed_result.zig").contains(Output.Values))
        @compileError("zigexec.finishWith: output success values must survive output cleanup");
    return struct {
        input: Input,
        output: Output,
        pub const Values = Output.Values;
        pub const can_error = traits.canError(Input) or traits.canError(Output);
        pub const one_shot = traits.isOneShot(Input) or traits.isOneShot(Output);

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: core.TypedReceiver(Values, R),
                input: core.OperationOf(Input, Child(true)) = undefined,
                output: core.OperationOf(Output, Child(false)) = undefined,
                bridge: StopBridge(R, 3) = .{},
                winner: std.atomic.Value(bool) = .init(false),
                result: core.Completion(Values) = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.bridge.bindParent(self.receiver.getEnv().stop_token, self, cancel);
                    if (self.bridge.token().stopRequested()) {
                        self.result = .stopped;
                        self.bridge.discardRemaining(2);
                    } else {
                        self.input.start();
                        self.output.start();
                    }
                    self.finishOne();
                }

                fn Child(comptime is_input: bool) type {
                    const V = if (is_input) Input.Values else Values;
                    return struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) core.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), values: *const V) void {
                            self.retire(if (is_input) null else .{ .value = values.* });
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            self.retire(.{ .err = err });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.retire(.stopped);
                        }
                        fn retire(self: @This(), completion: ?core.Completion(Values)) void {
                            const op = self.op;
                            // Signal the other branch before cleanup, which may
                            // be waiting for cancellation of that branch.
                            if (completion) |result| {
                                if (!op.winner.swap(true, .acq_rel)) {
                                    op.result = result;
                                    op.bridge.requestStop();
                                }
                            }
                            const retired = Retired{ .op = op };
                            if (is_input) core.cleanupOperation(&op.input, retired) else core.cleanupOperation(&op.output, retired);
                        }
                        const Retired = struct {
                            op: *Op,
                            pub fn run(self: @This()) void {
                                self.op.finishOne();
                            }
                        };
                    };
                }

                fn cancel(ptr: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    if (self.bridge.forwardStop()) self.finishOne();
                }

                fn finishOne(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.bridge.deinit();
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    self.receiver.complete(&self.result);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            const Op = Operation(@TypeOf(receiver));
            out.* = .{ .receiver = .init(receiver) };
            core.connectChild(&out.input, self.input, Op.Child(true){ .op = out });
            core.connectChild(&out.output, self.output, Op.Child(false){ .op = out });
        }
    };
}
