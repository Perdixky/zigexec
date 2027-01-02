//! First completion wins; cancel peers and retire every branch before forwarding.
const std = @import("std");
const FanIn = @import("../detail/fan_in.zig").FanIn;
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");

fn validate(comptime Senders: type) void {
    if (@typeInfo(Senders) != .@"struct") @compileError("zigexec.whenAny: expected a tuple or named struct of senders");
    const fields = @typeInfo(Senders).@"struct";
    if (fields.field_types.len == 0) @compileError("zigexec.whenAny: requires at least one sender");
    for (fields.field_types) |S| @import("../protocol/sender.zig").requireSender(S, S, "whenAny");
}

fn Operations(comptime Senders: type, comptime Parent: type) type {
    const fields = @typeInfo(Senders).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |S, i| {
        types[i] = operation_contract.ChildOf(S, Parent.Child(i));
    }
    return @Tuple(&types);
}

pub fn WhenAny(comptime Senders: type) type {
    validate(Senders);
    const fields = @typeInfo(Senders).@"struct";
    const count = fields.field_types.len;
    const Success = @import("../detail/alternatives.zig").Success(fields);
    return struct {
        senders: Senders,
        pub const Values = Success.Values;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.Topology.static);
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const Group = FanIn(fields.field_types, E);
            const may_stop = out == .stopped and (E == void or @FieldType(E, "stop_token") != tokens.NeverStopToken);
            // A joined first branch wins before the second start. All other
            // branches still have to run and retire before delivery.
            const possible = if (Group.needsArrival(0)) Group.any(out) else behavior.ChannelOf(fields.field_types[0], Group.ChildEnv, out).reachable;
            return Group.Delivery(may_stop or possible);
        }

        pub fn Operation(comptime R: type) type {
            const Group = FanIn(fields.field_types, receiver_contract.EnvOf(R));
            const first_wins = !Group.needsArrival(0);
            const serial = first_wins or Group.serialClaims(null);
            return struct {
                receiver: receivers.Receiver(Values, R),
                children: Branches = undefined,
                bridge: Group.Bridge(R) = .{},
                winner: if (serial) usize else std.atomic.Value(usize) = if (serial) count else .init(count),
                result: receivers.Receiver(Values, R).Pending = undefined,
                const Op = @This();
                const Branches = Operations(Senders, Op);
                pub const deinit = if (operation_contract.anyHook(@typeInfo(Branches).@"struct".field_types, .deinit)) releaseBranches else null;
                fn releaseBranches(self: *Op) lifetime.DeinitAllResult(*Branches) {
                    return lifetime.cleanupOperations(&self.children);
                }

                pub fn reset(self: *Op) lifetime.ResetAllResult(*Branches) {
                    self.bridge = .{};
                    self.clearWinner();
                    return lifetime.resetOperations(&self.children);
                }

                pub fn start(self: *Op) void {
                    if (Group.stoppable) self.bridge.bindParent(self.receiver.getEnv(), self, cancel);
                    if (Group.stoppable and self.bridge.token().stopRequested()) {
                        // No child was started. Retire their reserved arrivals together.
                        self.result = .stopped;
                        if (!Group.all_synchronous) self.bridge.discardRemaining(Group.pending);
                    } else {
                        inline for (&self.children) |*child| child.start();
                    }
                    self.finishOne();
                }
                fn Child(comptime i: usize) type {
                    return struct {
                        pub const __zigexec_repeated = receivers.isRepeated(R);
                        op: *Op,
                        pub fn getEnv(self: @This()) Group.ChildEnv {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), outcome: anytype) void {
                            var values = outcome catch |e| {
                                if (self.op.claim(i)) {
                                    self.op.result = .{ .err = .init(e) };
                                    self.op.bridge.requestStop();
                                }
                                if (comptime Group.needsArrival(i)) self.op.finishOne();
                                return;
                            };
                            if (self.op.claim(i)) {
                                ownership.assertDetached(&values, &self.op.children[i]);
                                self.op.result = .{ .value = Success.pack(values) };
                                self.op.bridge.requestStop();
                            } else {
                                ownership.discardOwned(&values);
                            }
                            if (comptime Group.needsArrival(i)) self.op.finishOne();
                        }
                        pub fn setStopped(self: @This()) void {
                            if (self.op.claim(i)) {
                                self.op.result = .stopped;
                                self.op.bridge.requestStop();
                            }
                            if (comptime Group.needsArrival(i)) self.op.finishOne();
                        }
                    };
                }
                fn claim(self: *Op, comptime index: usize) bool {
                    if (first_wins) {
                        if (index != 0) return false;
                        self.winner = 0;
                        return true;
                    }
                    if (serial) {
                        if (self.winner != count) return false;
                        self.winner = index;
                        return true;
                    }
                    return self.winner.cmpxchgStrong(count, index, .acq_rel, .acquire) == null;
                }
                fn clearWinner(self: *Op) void {
                    if (serial) self.winner = count else self.winner.store(count, .monotonic);
                }
                fn cancel(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (Group.all_synchronous) return self.bridge.requestStop();
                    if (!self.bridge.forwardStop()) return;
                    self.finishOne();
                }
                fn finishOne(self: *Op) void {
                    if (!Group.all_synchronous and !self.bridge.release()) return;
                    self.bridge.deinit();
                    if (Group.stoppable and self.receiver.getEnv().stop_token.stopRequested()) {
                        self.result.discardValue();
                        self.result = .stopped;
                        self.clearWinner();
                    }
                    self.result.deliver(self.receiver);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (fields.field_names, 0..) |name, i| {
                const r = Operation(@TypeOf(receiver)).Child(i){ .op = out };
                receivers.connectChild(&out.children[i], @field(self.senders, name), r);
            }
        }
    };
}
pub fn whenAny(senders: anytype) WhenAny(@TypeOf(senders)) {
    return .{ .senders = senders };
}
