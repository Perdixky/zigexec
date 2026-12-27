const std = @import("std");
const behaviour = @import("../detail/completion_behaviour.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const protocol = @import("../execution/protocol.zig");

fn ChildTuple(comptime Senders: type, comptime Parent: type, comptime results: bool) type {
    const fields = @typeInfo(Senders).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |f, i| types[i] = if (results) ?protocol.ValueRef(f.Values) else protocol.OperationOf(f, Parent.Child(i));
    return @Tuple(&types);
}

pub fn WhenAll(comptime Senders: type) type {
    const inputs = @typeInfo(Senders).@"struct".field_types;
    const count = inputs.len;
    comptime if (count < 2) @compileError("zigexec.whenAll: requires at least two senders");

    const V = @import("../detail/tuple.zig").AllValues(Senders);
    return struct {
        senders: Senders,
        pub const Values = V;
        const Self = @This();
        // Each child sees our private StopToken. When each start joins
        // its completion, only the calling thread delivers the group.
        const synchronous = behaviour.chain(inputs, protocol.Env).isSynchronous();
        pub const completion_behaviour: behaviour.CompletionBehaviour = if (synchronous) .inline_completion else .unknown;

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"children"};
                deinit_state: protocol.DeinitStorage(@typeInfo(ChildTuple(Senders, Op, false)).@"struct".field_types) = .{},
                receiver: protocol.TypedReceiver(V, R),
                children: ChildTuple(Senders, Op, false) = undefined,
                output: V = undefined,
                results: ChildTuple(Senders, Op, true) = undefined,
                // With synchronous children only start() delivers. Otherwise hold one
                // extra reference until every child has been started.
                bridge: StopBridge(R, if (synchronous) null else count + 1) = .{},
                claimed: if (synchronous) void else std.atomic.Value(bool) = if (synchronous) {} else .init(false),
                failure: ?protocol.TypedReceiver(V, R).Failure = null,
                started: StartGuard = .{},
                const Op = @This();
                pub fn reset(self: *Op) void {
                    self.bridge = .{};
                    if (!synchronous) self.claimed.store(false, .monotonic);
                    self.failure = null;
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (comptime @FieldType(protocol.EnvOf(R), "stop_token") != protocol.NeverStopToken)
                        self.bridge.bindParent(self.receiver.getEnv(), self, requestStop);
                    inline for (&self.children) |*child| child.start();
                    if (synchronous) return self.deliver();
                    self.finishOne();
                }
                fn Child(comptime i: usize) type {
                    return struct {
                        pub const __zigexec_repeated = protocol.isRepeated(R);
                        op: *Op,
                        pub fn getEnv(self: @This()) protocol.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), result: anytype) void {
                            const values = result catch |e| {
                                self.op.results[i] = null;
                                const first = if (synchronous) self.op.failure == null else !self.op.claimed.swap(true, .monotonic);
                                if (first) self.op.failure = .init(e);
                                self.op.bridge.requestStop();
                                self.op.finishOne();
                                return;
                            };
                            self.op.results[i] = values;
                            self.op.finishOne();
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.results[i] = null;
                            self.op.bridge.requestStop();
                            self.op.finishOne();
                        }
                    };
                }
                fn requestStop(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (synchronous) return self.bridge.requestStop();
                    if (!self.bridge.forwardStop()) return;
                    self.finishOne();
                }
                fn discardResults(self: *Op) void {
                    inline for (self.results) |result| if (result) |v| protocol.discardOwned(v);
                }
                fn finishOne(self: *Op) void {
                    if (!synchronous and self.bridge.release()) self.deliver();
                }
                fn deliver(self: *Op) void {
                    self.bridge.deinit();
                    if (self.failure) |failure| {
                        self.discardResults();
                        return failure.deliver(self.receiver);
                    }
                    inline for (self.results) |result| {
                        if (result == null) {
                            self.discardResults();
                            return self.receiver.setStopped();
                        }
                    }
                    comptime var offset = 0;
                    inline for (self.results) |result| {
                        inline for (@typeInfo(@TypeOf(result.?.*)).@"struct".field_types, 0..) |_, j|
                            self.output[offset + j] = protocol.moveValue(&result.?[j]);
                        offset += @typeInfo(@TypeOf(result.?.*)).@"struct".field_types.len;
                    }
                    self.receiver.setValue(&self.output);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (self.senders, 0..) |sender, i| protocol.connectChild(&out.children[i], sender, Operation(@TypeOf(receiver)).Child(i){ .op = out });
        }
    };
}

pub fn whenAll(senders: anytype) WhenAll(@TypeOf(senders)) {
    return .{ .senders = senders };
}
