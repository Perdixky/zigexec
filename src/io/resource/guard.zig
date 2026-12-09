//! Borrow-guarding sender wrapper that pins a resource Control block through
//! child execution and cleanup, forwarding owner-close cancellation.
const core = @import("../../execution/protocol.zig");
const fluent = @import("../../execution/sender.zig");
const StopBridge = @import("../../detail/stop_bridge.zig").StopBridge;
const Control = @import("control.zig").Control;

pub fn Guard(comptime Child: type) type {
    return struct {
        sender: Child,
        control: ?*Control,
        pub const Values = Child.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const outer_stoppable = @FieldType(core.EnvOf(R), "stop_token") != core.NeverStopToken;
            const Mode = enum(u8) { passthrough, direct_control, merged };
            return struct {
                receiver: core.TypedReceiver(Values, R),
                control: ?*Control,
                child: core.OperationOf(Child, *Op) = undefined,
                bridge: if (outer_stoppable) StopBridge(R, 1) else void = if (outer_stoppable) .{} else {},
                owner_stop: if (outer_stoppable) core.StopCallback else void = if (outer_stoppable) .{} else {},
                result: core.Completion(Values) = undefined,
                mode: if (outer_stoppable) Mode else void = if (outer_stoppable) .passthrough else {},
                const Op = @This();

                pub fn getEnv(self: *Op) core.Env {
                    const token: core.StopToken = if (comptime outer_stoppable) switch (self.mode) {
                        .passthrough => self.receiver.getEnv().stop_token,
                        .direct_control => self.control.?.stop.token(),
                        .merged => self.bridge.token(),
                    } else if (self.control) |control| control.stop.token() else .{};
                    return self.receiver.getEnv().withStopToken(token);
                }

                pub fn start(self: *Op) void {
                    if (comptime outer_stoppable) {
                        const token = self.receiver.getEnv().stop_token;
                        if (token.stopRequested()) return self.receiver.setStopped();
                        const control = self.control orelse return self.child.start();
                        if (!control.acquire()) return self.receiver.setError(error.ResourceClosed);
                        if (self.mode == .merged) {
                            self.owner_stop.init(control.stop.token(), self, cancel);
                            self.bridge.bindParent(token, self, cancel);
                        }
                        self.child.start();
                    } else {
                        if (self.control) |control| {
                            if (!control.acquire()) return self.receiver.setError(error.ResourceClosed);
                        }
                        self.child.start();
                    }
                }

                fn cancel(ptr: *anyopaque) void {
                    comptime if (!outer_stoppable) unreachable;
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    if (!self.bridge.forwardStop()) return;
                    self.completeOne();
                }

                fn completeOne(self: *Op) void {
                    comptime if (!outer_stoppable) unreachable;
                    if (!self.bridge.release()) return;
                    self.owner_stop.deinit();
                    self.bridge.deinit();
                    if (self.control) |control| control.drop();
                    self.receiver.complete(&self.result);
                }

                const Retired = struct {
                    op: *Op,
                    pub fn run(self: @This()) void {
                        if (comptime outer_stoppable) {
                            if (self.op.mode == .merged) return self.op.completeOne();
                        }
                        if (self.op.control) |control| control.drop();
                        self.op.receiver.complete(&self.op.result);
                    }
                };

                fn retire(self: *Op, result: core.Completion(Values)) void {
                    self.result = result;
                    core.cleanupOperation(&self.child, Retired{ .op = self });
                }
                pub fn setValue(self: *Op, val: *const Values) void {
                    self.retire(.{ .value = val.* });
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.retire(.{ .err = err });
                }
                pub fn setStopped(self: *Op) void {
                    self.retire(.stopped);
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .control = self.control };
            if (comptime @FieldType(core.EnvOf(@TypeOf(receiver)), "stop_token") != core.NeverStopToken) {
                const token = out.receiver.getEnv().stop_token;
                out.mode = if (self.control) |control|
                    if (!token.stopPossible())
                        .direct_control
                    else if (token.source == &control.stop)
                        .passthrough
                    else
                        .merged
                else
                    .passthrough;
            }
            core.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn guard(control: ?*Control, sender: anytype) fluent.Sender(Guard(@TypeOf(sender))) {
    return fluent.asSender(Guard(@TypeOf(sender)){ .sender = sender, .control = control });
}
