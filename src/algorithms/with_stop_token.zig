const ownership = @import("../execution/ownership.zig");
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");

pub fn WithStopToken(comptime S: type) type {
    return struct {
        sender: S,
        token: tokens.StopToken,
        pub const Values = S.Values;
        // A concurrent stop can hold the last reference to the bridge.
        fn needsBridge(comptime E: type) bool {
            return E == void or @FieldType(E, "stop_token") != tokens.NeverStopToken;
        }
        pub const CompletionBehavior = behavior.Routes(Route, topology);
        fn topology(comptime E: type) behavior.Topology {
            return behavior.topology(S, environment.WithToken(E, tokens.StopToken));
        }
        fn joinsAtStart(comptime E: type) bool {
            return behavior.timing(S, environment.WithToken(E, tokens.StopToken)) == .synchronous;
        }
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const path = behavior.ChannelOf(S, environment.WithToken(E, tokens.StopToken), out);
            if (!needsBridge(E) or !path.reachable) return path;
            // A single token forwards on the child thread. A synchronous
            // merge delivers from start() after unregistering both callbacks.
            return struct {
                const delivery = if (E != void and joinsAtStart(E)) behavior.Either(path, behavior.Direct) else behavior.Unknown;
                pub const timing = delivery.timing;
                pub const affinity = delivery.affinity;
                pub const __zigexec_tail = delivery.__zigexec_tail;
            };
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            const outer_stoppable = needsBridge(receiver_contract.EnvOf(R));
            if (!outer_stoppable) {
                return struct {
                    receiver: receivers.Receiver(Values, R),
                    token: tokens.StopToken,
                    child: ChildOp = undefined,
                    const Op = @This();
                    const ChildOp = operation_contract.ChildOf(S, *Op);
                    pub const __zigexec_repeated = receivers.isRepeated(R);
                    pub const deinit = lifetime.ForwardChild(Op).deinit;
                    pub const reset = lifetime.ForwardChild(Op).reset;

                    pub fn start(self: *Op) void {
                        self.child.start();
                    }
                    pub fn getEnv(self: *Op) environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken) {
                        return self.receiver.getEnv().withStopToken(self.token);
                    }
                    pub fn setValue(self: *Op, result: anytype) void {
                        self.receiver.setValue(result);
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            const synchronous = joinsAtStart(receiver_contract.EnvOf(R));
            return struct {
                receiver: receivers.Receiver(Values, R),
                token: tokens.StopToken,
                // The child can capture this token at connect time. Registrations
                // only need to survive start() for a synchronous child.
                bridge: if (synchronous) tokens.StopSource else StopBridge(R, 2) = .{},
                added_stop: if (synchronous) void else tokens.StopCallback = if (synchronous) {} else .{},
                slot: Slot = .{ .child = undefined },
                mode: enum(u8) { upstream, added, merged } = .added,
                const Op = @This();
                const ChildOp = operation_contract.ChildOf(S, *Op);
                pub const __zigexec_repeated = receivers.isRepeated(R);
                const Pending = receivers.Receiver(Values, R).Pending;
                const Slot = @import("../execution/child_slot.zig").Handoff(ChildOp, if (synchronous) *Pending else Pending, synchronous or __zigexec_repeated);
                pub const deinit = if (operation_contract.hasDeinit(Slot)) releaseSlot else null;
                fn releaseSlot(self: *Op) lifetime.DeinitResult(Slot) {
                    return lifetime.cleanupOperation(&self.slot);
                }

                pub fn reset(self: *Op) lifetime.ResetResult(Slot) {
                    if (self.mode == .merged) self.bridge = .{};
                    return lifetime.resetOperation(&self.slot);
                }

                pub fn start(self: *Op) void {
                    if (self.mode != .merged) return self.slot.child.start();
                    if (synchronous) {
                        var result: Pending = undefined;
                        self.slot.result = &result;
                        var parent: tokens.StopCallback = .{};
                        var added: tokens.StopCallback = .{};
                        if (!parent.initIn(self.receiver.getEnv(), self, requestStop)) requestStop(self);
                        added.init(self.token, self, requestStop);
                        self.slot.child.start();
                        // Both removals join any concurrent dispatch before delivery.
                        added.deinit();
                        parent.deinit();
                        self.bridge.deinit();
                        self.slot.result = undefined;
                        return result.deliver(self.receiver);
                    }
                    self.bridge.bindParent(self.receiver.getEnv(), self, requestStop);
                    self.added_stop.init(self.token, self, requestStop);
                    self.slot.child.start();
                    self.release();
                }
                fn requestStop(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (synchronous) {
                        _ = self.bridge.requestStop();
                        return;
                    }
                    if (!self.bridge.forwardStop()) return;
                    self.release();
                }
                pub fn getEnv(self: *Op) environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken) {
                    const active: tokens.StopToken = switch (self.mode) {
                        .upstream => self.receiver.getEnv().stop_token,
                        .added => self.token,
                        .merged => self.bridge.token(),
                    };
                    return self.receiver.getEnv().withStopToken(active);
                }
                fn release(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.added_stop.deinit();
                    self.bridge.deinit();
                    self.slot.result.deliver(self.receiver);
                }
                fn finish(self: *Op, result: Pending) void {
                    if (synchronous) {
                        self.slot.result.* = result;
                        return;
                    }
                    self.slot.save(result);
                    self.release();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    if (self.mode != .merged) return self.receiver.setValue(result);
                    if (result) |values| {
                        ownership.assertDetached(&values, &self.slot.child);
                        self.finish(.{ .value = values });
                    } else |err| self.finish(.{ .err = .init(err) });
                }
                pub fn setStopped(self: *Op) void {
                    if (self.mode != .merged) return self.receiver.setStopped();
                    self.finish(.stopped);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .token = self.token };
            if (comptime @FieldType(receiver_contract.EnvOf(@TypeOf(receiver)), "stop_token") != tokens.NeverStopToken) {
                const upstream = out.receiver.getEnv().stop_token;
                out.mode = if (!upstream.stopPossible())
                    .added
                else if (!self.token.stopPossible() or upstream.source == self.token.source)
                    .upstream
                else
                    .merged;
                receivers.connectChild(&out.slot.child, self.sender, out);
            } else receivers.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn withStopToken(sender: anytype, token: tokens.StopToken) WithStopToken(@TypeOf(sender)) {
    return .{ .sender = sender, .token = token };
}
