const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");

pub fn WithStopToken(comptime S: type) type {
    return struct {
        sender: S,
        token: c.StopToken,
        pub const Values = S.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            const child = behaviour.getCompletionBehaviour(S, c.Env);
            if (E != void and @FieldType(E, "stop_token") == c.NeverStopToken) return child;
            // A concurrent stop can hold the last reference to the bridge.
            return .{ .topology = child.topology };
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            const outer_stoppable = @FieldType(c.EnvOf(R), "stop_token") != c.NeverStopToken;
            if (!outer_stoppable) {
                return struct {
                    pub const deinit_children = .{"child"};
                    receiver: c.TypedReceiver(Values, R),
                    token: c.StopToken,
                    child: c.OperationOf(S, *Op) = undefined,
                    started: StartGuard = .{},
                    const Op = @This();
                    pub const __zigexec_repeated = c.isRepeated(R);
                    pub fn start(self: *Op) void {
                        self.started.begin();
                        self.child.start();
                    }
                    pub fn getEnv(self: *Op) c.Env {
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
            return struct {
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                token: c.StopToken,
                bridge: StopBridge(R, 2) = .{},
                added_stop: c.StopCallback = .{},
                child: c.OperationOf(S, *Op) = undefined,
                result: c.TypedReceiver(Values, R).Pending(true) = undefined,
                mode: enum(u8) { upstream, added, merged } = .added,
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                pub fn reset(self: *Op) void {
                    if (self.mode == .merged) self.bridge = .{};
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (self.mode != .merged) return self.child.start();
                    self.bridge.bindParent(self.receiver.getEnv(), self, requestStop);
                    self.added_stop.init(self.token, self, requestStop);
                    self.child.start();
                    self.release();
                }
                fn requestStop(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (!self.bridge.forwardStop()) return;
                    self.release();
                }
                pub fn getEnv(self: *Op) c.Env {
                    const active: c.StopToken = switch (self.mode) {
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
                    self.result.deliver(self.receiver);
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    if (self.mode != .merged) return self.receiver.setValue(result);
                    self.result = if (result) |values| .{ .value = values } else |err| .{ .err = .init(err) };
                    self.release();
                }
                pub fn setStopped(self: *Op) void {
                    if (self.mode != .merged) return self.receiver.setStopped();
                    self.result = .stopped;
                    self.release();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .token = self.token };
            if (comptime @FieldType(c.EnvOf(@TypeOf(receiver)), "stop_token") != c.NeverStopToken) {
                const upstream = out.receiver.getEnv().stop_token;
                out.mode = if (!upstream.stopPossible())
                    .added
                else if (!self.token.stopPossible() or upstream.source == self.token.source)
                    .upstream
                else
                    .merged;
            }
            c.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn withStopToken(sender: anytype, token: c.StopToken) WithStopToken(@TypeOf(sender)) {
    return .{ .sender = sender, .token = token };
}
