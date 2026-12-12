const traits = @import("../detail/completion_traits.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const c = @import("../execution/protocol.zig");

pub fn WithStopToken(comptime S: type) type {
    return struct {
        sender: S,
        token: c.StopToken,
        pub const Values = S.Values;
        pub const can_error = traits.canError(S);
        pub const one_shot = traits.isOneShot(S);
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            const outer_stoppable = @FieldType(c.EnvOf(R), "stop_token") != c.NeverStopToken;
            if (!outer_stoppable) {
                return struct {
                    receiver: c.TypedReceiver(Values, R),
                    token: c.StopToken,
                    child: c.OperationOf(S, *Op) = undefined,
                    started: StartGuard = .{},
                    const Op = @This();
                    pub const needs_cleanup = c.needsCleanup(c.OperationOf(S, *Op));
                    pub fn cleanup(self: *Op, continuation: anytype) void {
                        c.cleanupOperation(&self.child, continuation);
                    }
                    pub fn start(self: *Op) void {
                        self.started.begin();
                        self.child.start();
                    }
                    pub fn getEnv(self: *Op) c.Env {
                        return self.receiver.getEnv().withStopToken(self.token);
                    }
                    pub fn setValue(self: *Op, values: *const Values) void {
                        self.receiver.setValue(values);
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.receiver.setError(err);
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            return struct {
                receiver: c.TypedReceiver(Values, R),
                token: c.StopToken,
                bridge: StopBridge(R, 2) = .{},
                added_stop: c.StopCallback = .{},
                child: c.OperationOf(S, *Op) = undefined,
                result: c.CompletionRef(Values) = undefined,
                mode: enum(u8) { upstream, added, merged } = .added,
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = c.needsCleanup(c.OperationOf(S, *Op));
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    c.cleanupOperation(&self.child, continuation);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (self.mode != .merged) return self.child.start();
                    self.bridge.bindParent(self.receiver.getEnv().stop_token, self, requestStop);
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
                fn complete(self: *Op, result: c.CompletionRef(Values)) void {
                    if (self.mode != .merged) return self.receiver.completeRef(result);
                    self.result = result;
                    self.release();
                }
                fn release(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.added_stop.deinit();
                    self.bridge.deinit();
                    self.receiver.completeRef(self.result);
                }
                pub fn setValue(self: *Op, values: *const Values) void {
                    self.complete(.{ .value = values });
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.complete(.{ .err = err });
                }
                pub fn setStopped(self: *Op) void {
                    self.complete(.stopped);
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
