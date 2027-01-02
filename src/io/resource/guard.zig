//! Borrow-guarding sender wrapper that pins a resource Control block through
//! child execution and cleanup, forwarding owner-close cancellation.
const completions = @import("../../protocol/completion.zig");
const environment = @import("../../protocol/environment.zig");
const receiver_contract = @import("../../protocol/receiver.zig");
const tokens = @import("../../protocol/stop_token.zig");
const child_slots = @import("../../execution/child_slot.zig");
const lifetime = @import("../../execution/cleanup.zig");
const receivers = @import("../../execution/receiver.zig");
const fluent = @import("../../execution/sender.zig");
const StopBridge = @import("../../detail/stop_bridge.zig").StopBridge;
const Control = @import("control.zig").Control;

// Only internal I/O operations that run entirely on the owning reactor can
// borrow both tokens directly. General children still see one merged token.
const IoEnv = struct {
    stop_token: tokens.StopToken,
    owner_stop: tokens.StopToken = .{},
    cancel_slot: @FieldType(environment.Env, "cancel_slot") = null,
};

pub fn ownerStop(env: anytype) tokens.StopToken {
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
            const outer_stoppable = @FieldType(receiver_contract.EnvOf(R), "stop_token") != tokens.NeverStopToken;
            const Mode = enum(u8) { passthrough, direct_control, merged, watched };
            return struct {
                receiver: receivers.Receiver(Values, R),
                control: ?*Control,
                child: ChildOp = .{},
                retirement: lifetime.Cleanup(ChildOp, Op, retired) = .{},
                bridge: if (outer_stoppable) StopBridge(R, 1) else void = if (outer_stoppable) .{} else {},
                owner_stop: if (outer_stoppable) tokens.StopCallback else void = if (outer_stoppable) .{} else {},
                result: if (outer_stoppable or !synchronous) completions.Completion(Values) else void = undefined,
                mode: if (outer_stoppable) Mode else void = if (outer_stoppable) .passthrough else {},
                const Op = @This();
                const ChildOp = child_slots.RetiringChild(Child, *Op);
                const synchronous = lifetime.DeinitResult(ChildOp) == void;
                // Query the raw operation before lifecycle inference asks for our environment.
                const Impl = @import("../../protocol/sender.zig").Implementation(Child);
                const local_io = outer_stoppable and @hasDecl(Impl.Operation(*Op), "ioReactor");

                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;

                pub fn getEnv(self: *Op) if (local_io) IoEnv else environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken) {
                    const token: tokens.StopToken = if (comptime outer_stoppable) switch (self.mode) {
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

                pub fn reset(self: *Op) lifetime.ResetResult(ChildOp) {
                    if (comptime outer_stoppable) {
                        if (self.mode == .merged) self.bridge = .{};
                        if (self.mode == .watched) self.mode = .merged;
                    }
                    return lifetime.resetOperation(&self.child);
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
                                const child = lifetime.nodePtr(&self.child.op);
                                if (child.ioReactor()) |ctx| {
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
                    self.receiver.complete(self.result);
                }

                fn retired(self: *Op) void {
                    if (comptime outer_stoppable) {
                        if (self.mode == .merged) return self.completeOne();
                    }
                    if (self.control) |control| control.drop();
                    self.receiver.complete(self.result);
                }

                // A merged cancellation callback may be the last to release
                // the borrow even when the child has no asynchronous cleanup.
                fn retire(self: *Op, result: anytype) void {
                    const stopped = @TypeOf(result) == void;
                    if (synchronous and (!outer_stoppable or self.mode != .merged)) {
                        lifetime.cleanupOperation(&self.child);
                        if (self.control) |control| control.drop();
                        if (stopped) return self.receiver.setStopped();
                        return self.receiver.setValue(result);
                    }
                    self.result = if (stopped) .stopped else if (result) |values|
                        .{ .value = values }
                    else |err|
                        .{ .err = err };
                    self.retirement.start(&self.child, self);
                }
                pub fn setValue(self: *Op, result: anyerror!Values) void {
                    self.retire(result);
                }
                pub fn setStopped(self: *Op) void {
                    self.retire({});
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .control = self.control };
            if (comptime @FieldType(receiver_contract.EnvOf(@TypeOf(receiver)), "stop_token") != tokens.NeverStopToken) {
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
