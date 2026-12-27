//! Start the body on upstream success. Keep the upstream operation and
//! callback alive through join, including when the factory failed after spawn.
const c = @import("../execution/protocol.zig");
const managed = @import("../scopes/async_scope.zig");
const CountingScope = @import("../scopes/counting_scope.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const Empty = @Tuple(&.{});

pub fn LetAsyncScope(comptime S: type, comptime F: type) type {
    const Args = @Tuple(&[_]type{managed.Token} ++ @typeInfo(S.Values).@"struct".field_types);
    const concrete = @import("../detail/diagnostics.zig").isSender(F);
    const discard_body = concrete and c.senderNeedsDiscard(F);
    const Result = if (concrete) F else c.CheckedResult(F, Args, "letAsyncScope");
    const Body = c.Payload(Result);
    if (Body != void) @import("../detail/diagnostics.zig").requireSender(Body, F, "letAsyncScope");
    const V = if (Body == void) Empty else Body.Values;
    if (@import("../execution/value_traits.zig").borrowsOperation(V))
        @compileError("zigexec.letAsyncScope: consume borrowed results inside the scope before joining");
    return struct {
        sender: S,
        callback: F,
        pub const Values = V;
        pub const completion_behaviour: @import("../detail/completion_behaviour.zig").CompletionBehaviour = .{ .topology = .dynamic };
        const Self = @This();

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .callback = self.callback };
            c.connectChild(&out.upstream, self.sender, out);
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"upstream"};
                receiver: c.TypedReceiver(V, R),
                callback: F,
                pending: if (discard_body) bool else void = if (discard_body) true else {},
                upstream: c.OperationOf(S, *Op) = undefined,
                state: managed.State = .{},
                stop: c.StopCallbackFor(R) = .{},
                active: union {
                    body: if (Body == void) void else c.OperationOf(Body, BodyReceiver),
                    join_op: c.OperationOf(CountingScope.Join, Joined),
                } = undefined,
                result: c.Completion(V) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                pub const needs_cleanup = discard_body;

                pub fn deinit(self: *Op) void {
                    if (discard_body and self.pending) {
                        self.pending = false;
                        c.discardSender(&self.callback);
                    }
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn reset(self: *Op) void {
                    self.state = .{};
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (discard_body and !self.pending) return self.receiver.setStopped();
                    self.upstream.start();
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }

                fn cancel(ptr: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    self.state.scope.requestStop();
                }
                pub fn setValue(self: *Op, outcome: anyerror!c.ValueRef(S.Values)) void {
                    const values = outcome catch |err| return self.receiver.setValue(err);
                    const env = self.getEnv();
                    self.state.env = env.withStopToken(c.NeverStopToken{});
                    self.stop.init(env.stop_token, self, cancel);
                    const token = managed.Token{ .state = &self.state };
                    if (discard_body) self.pending = false;
                    const result = if (concrete) blk: {
                        c.discardOwned(values);
                        break :blk self.callback;
                    } else c.invokeStored(&self.callback, .{token} ++ c.moveValue(values));
                    const body = if (@typeInfo(Result) == .error_union) result catch |err| {
                        self.state.fail(err);
                        self.result = .{ .err = err };
                        return self.join();
                    } else result;
                    if (Body == void) {
                        self.result = .{ .value = .{} };
                        return self.join();
                    }
                    self.active = .{ .body = undefined };
                    c.connectChild(&self.active.body, body, BodyReceiver{ .op = self });
                    self.active.body.start();
                }
                const BodyReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) c.Env {
                        return self.op.state.env.withStopToken(self.op.state.scope.stop.token());
                    }
                    pub fn setValue(self: @This(), result: anyerror!c.ValueRef(V)) void {
                        const values = result catch |err| return self.finish(.{ .err = err });
                        self.finish(.{ .value = c.moveValue(values) });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: @This(), result: c.Completion(V)) void {
                        const op = self.op;
                        op.result = result;
                        switch (result) {
                            .value => {},
                            .err => |err| op.state.fail(err),
                            .stopped => op.state.scope.requestStop(),
                        }
                        // A returned associated sender can hold a registration
                        // until cleanup. Retire it before waiting on that count.
                        c.cleanupOperation(&op.active.body, c.CleanupContinuation.init(op, Op.join));
                    }
                };
                fn join(self: *Op) void {
                    // Do not close. Active children may still register work.
                    self.active = .{ .join_op = undefined };
                    c.connectChild(&self.active.join_op, self.state.scope.join(), Joined{ .op = self });
                    self.active.join_op.start();
                }
                const Joined = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) c.UnstoppableEnv {
                        return self.op.state.env;
                    }
                    pub fn setValue(self: @This(), result: anyerror!c.ValueRef(Empty)) void {
                        _ = result catch |err| return self.finish(.{ .err = err });
                        self.finish(null);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: @This(), join_failure: ?c.Completion(V)) void {
                        const op = self.op;
                        op.stop.deinit();
                        op.state.scope.deinit();
                        if (op.state.failure) |err| {
                            op.result.discardValue();
                            op.result = .{ .err = err };
                        } else if (join_failure) |failure| {
                            op.result.discardValue();
                            op.result = failure;
                        }
                        op.receiver.complete(&op.result);
                    }
                };
            };
        }
    };
}
