//! Start the body on upstream success. Keep the upstream operation and
//! callback alive through join, including when the factory failed after spawn.
const completions = @import("../protocol/completion.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const sender_contract = @import("../protocol/sender.zig");
const callback_contract = @import("../protocol/callback.zig");
const callable = @import("../meta/callable.zig");
const invocation = @import("../callbacks/invoke.zig");
const managed = @import("../scopes/async_scope.zig");
const CountingScope = @import("../scopes/counting_scope.zig");
const Empty = @Tuple(&.{});

pub fn LetAsyncScope(comptime S: type, comptime F: type) type {
    const Args = @Tuple(&[_]type{managed.Token} ++ @typeInfo(S.Values).@"struct".field_types);
    const concrete = sender_contract.isSender(F);
    const discard_body = concrete and sender_contract.senderNeedsDiscard(F);
    const Result = if (concrete) F else callback_contract.CheckedResult(F, Args, "letAsyncScope");
    const Body = callable.Payload(Result);
    if (Body != void) sender_contract.requireSender(Body, F, "letAsyncScope");
    const V = if (Body == void) Empty else Body.Values;
    return struct {
        sender: S,
        callback: F,
        pub const Values = V;
        pub const CompletionBehavior = struct {
            pub const topology: behavior.Topology = .dynamic;
        };
        const Self = @This();

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .callback = self.callback };
            receivers.connectChild(&out.upstream, self.sender, out);
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(V, R),
                callback: F,
                pending: if (discard_body) bool else void = if (discard_body) true else {},
                upstream: UpstreamOp = undefined,
                state: managed.State = .{},
                stop: receivers.StopCallbackFor(R) = .{},
                retirement: if (Body == void) void else lifetime.Cleanup(operation_contract.ChildOf(Body, BodyReceiver), Op, join) = undefined,
                active: union {
                    body: if (Body == void) void else operation_contract.ChildOf(Body, BodyReceiver),
                    join_op: operation_contract.ChildOf(CountingScope.Join, Joined),
                } = undefined,
                result: completions.Completion(V) = undefined,
                const Op = @This();
                const UpstreamOp = operation_contract.ChildOf(S, *Op);
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = if (discard_body or operation_contract.hasDeinit(UpstreamOp)) releaseUpstream else null;

                fn releaseUpstream(self: *Op) lifetime.DeinitResult(UpstreamOp) {
                    if (discard_body and self.pending) {
                        self.pending = false;
                        lifetime.discardSender(&self.callback);
                    }
                    return lifetime.cleanupOperation(&self.upstream);
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn reset(self: *Op) lifetime.ResetResult(UpstreamOp) {
                    self.state = .{};
                    return lifetime.resetOperation(&self.upstream);
                }

                pub fn start(self: *Op) void {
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
                pub fn setValue(self: *Op, outcome: anyerror!S.Values) void {
                    var values = outcome catch |err| return self.receiver.setValue(err);
                    ownership.assertDetached(&values, &self.upstream);
                    const env = self.getEnv();
                    self.state.env = env.toDynamic().withStopToken(tokens.NeverStopToken{});
                    self.stop.init(env.stop_token, self, cancel);
                    const token = managed.Token{ .state = &self.state };
                    if (discard_body) self.pending = false;
                    const result = if (concrete) blk: {
                        ownership.discardOwned(&values);
                        break :blk self.callback;
                    } else invocation.invokeStored(&self.callback, .{token} ++ values);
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
                    receivers.connectChild(&self.active.body, body, BodyReceiver{ .op = self });
                    self.active.body.start();
                }
                const BodyReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken) {
                        return self.op.getEnv().withStopToken(self.op.state.scope.stop.token());
                    }
                    pub fn setValue(self: @This(), result: anyerror!V) void {
                        const values = result catch |err| return self.finish(.{ .err = err });
                        ownership.assertDetached(&values, self.op);
                        self.finish(.{ .value = values });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: @This(), result: completions.Completion(V)) void {
                        const op = self.op;
                        op.result = result;
                        switch (result) {
                            .value => {},
                            .err => |err| op.state.fail(err),
                            .stopped => op.state.scope.requestStop(),
                        }
                        // A returned associated sender can hold a registration
                        // until cleanup. Retire it before waiting on that count.
                        op.retirement.start(&op.active.body, op);
                    }
                };
                fn join(self: *Op) void {
                    // Do not close. Active children may still register work.
                    self.active = .{ .join_op = undefined };
                    receivers.connectChild(&self.active.join_op, self.state.scope.join(), Joined{ .op = self });
                    self.active.join_op.start();
                }
                const Joined = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) environment.WithToken(receiver_contract.EnvOf(R), tokens.NeverStopToken) {
                        return self.op.getEnv().withStopToken(tokens.NeverStopToken{});
                    }
                    pub fn setValue(self: @This(), result: anyerror!Empty) void {
                        _ = result catch |err| return self.finish(.{ .err = err });
                        self.finish(null);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: @This(), join_failure: ?completions.Completion(V)) void {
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
                        op.receiver.complete(op.result);
                    }
                };
            };
        }
    };
}
