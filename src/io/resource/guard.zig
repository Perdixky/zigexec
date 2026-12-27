//! Borrow-guarding sender wrapper that pins a resource Control block through
//! child execution and cleanup, forwarding owner-close cancellation.
const core = @import("../../execution/protocol.zig");
const fluent = @import("../../execution/sender.zig");
const StopBridge = @import("../../detail/stop_bridge.zig").StopBridge;
const Control = @import("control.zig").Control;

// Only internal I/O operations that run entirely on the owning reactor can
// borrow both tokens directly. General children still see one merged token.
const IoEnv = struct {
    stop_token: core.StopToken,
    owner_stop: core.StopToken = .{},
    cancel_slot: @FieldType(core.Env, "cancel_slot") = null,
};

pub fn ownerStop(env: anytype) core.StopToken {
    return if (@TypeOf(env) == IoEnv) env.owner_stop else .{};
}

pub fn stopRequested(env: anytype) bool {
    return env.stop_token.stopRequested() or ownerStop(env).stopRequested();
}

pub fn Guard(comptime Child: type) type {
    return struct {
        sender: Child,
        control: ?*Control,
        pub const Values = Child.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const outer_stoppable = @FieldType(core.EnvOf(R), "stop_token") != core.NeverStopToken;
            const Mode = enum(u8) { passthrough, direct_control, merged, watched };
            return struct {
                receiver: core.TypedReceiver(Values, R),
                control: ?*Control,
                child: core.RetiringChild(Child, *Op) = .{},
                bridge: if (outer_stoppable) StopBridge(R, 1) else void = if (outer_stoppable) .{} else {},
                owner_stop: if (outer_stoppable) core.StopCallback else void = if (outer_stoppable) .{} else {},
                result: core.Completion(Values) = undefined,
                mode: if (outer_stoppable) Mode else void = if (outer_stoppable) .passthrough else {},
                const Op = @This();
                const local_io = outer_stoppable and @hasDecl(core.OperationOf(Child, *Op), "ioReactor");
                pub const deinit_children = .{"child"};
                pub const __zigexec_repeated = core.isRepeated(R);

                pub fn getEnv(self: *Op) if (local_io) IoEnv else core.Env {
                    const token: core.StopToken = if (comptime outer_stoppable) switch (self.mode) {
                        .passthrough, .watched => self.receiver.getEnv().stop_token,
                        .direct_control => self.control.?.stop.token(),
                        .merged => self.bridge.token(),
                    } else if (self.control) |control| control.stop.token() else .{};
                    const env = self.receiver.getEnv().withStopToken(token);
                    if (comptime !local_io) return env;
                    return .{
                        .stop_token = token,
                        .owner_stop = if (self.mode == .watched) self.control.?.stop.token() else .{},
                        .cancel_slot = env.cancel_slot,
                    };
                }

                pub fn reset(self: *Op) void {
                    if (comptime outer_stoppable) {
                        if (self.mode == .merged) self.bridge = .{};
                        if (self.mode == .watched) self.mode = .merged;
                    }
                }

                pub fn start(self: *Op) void {
                    if (comptime outer_stoppable) {
                        const env = self.receiver.getEnv();
                        if (env.stop_token.stopRequested()) return self.receiver.setStopped();
                        const control = self.control orelse return self.child.start();
                        if (!control.acquire()) return self.receiver.setValue(error.ResourceClosed);
                        if (self.mode == .merged) {
                            // Acquire the resource before inspecting the backend or TLS
                            // state. A reset may resume on a different thread.
                            if (comptime local_io) {
                                if (self.child.op.ioReactor()) |ctx| {
                                    if (ctx.watches.canWatchBoth(env.stop_token, control.stop.token())) {
                                        self.mode = .watched;
                                        return self.child.start();
                                    }
                                }
                            }
                            self.owner_stop.init(control.stop.token(), self, cancel);
                            self.bridge.bindParent(env, self, cancel);
                        }
                        self.child.start();
                    } else {
                        if (self.control) |control| {
                            if (!control.acquire()) return self.receiver.setValue(error.ResourceClosed);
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
                    self.child.retire(Retired{ .op = self });
                }
                pub fn setValue(self: *Op, result: anyerror!core.ValueRef(Values)) void {
                    const val = result catch |err| return self.retire(.{ .err = err });
                    self.retire(.{ .value = core.moveValue(val) });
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
            out.child.connect(self.sender, out);
        }
    };
}

pub fn guard(control: ?*Control, sender: anytype) fluent.Sender(Guard(@TypeOf(sender))) {
    return fluent.asSender(Guard(@TypeOf(sender)){ .sender = sender, .control = control });
}
