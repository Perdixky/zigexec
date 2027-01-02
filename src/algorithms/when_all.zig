const std = @import("std");
const FanIn = @import("../detail/fan_in.zig").FanIn;
const behavior = @import("../protocol/completion_behavior.zig");
const operation = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");

fn ChildTuple(comptime Senders: type, comptime Parent: type) type {
    const fields = @typeInfo(Senders).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |f, i| types[i] = operation.ChildOf(f, Parent.Child(i));
    return @Tuple(&types);
}

pub fn WhenAll(comptime Senders: type) type {
    const inputs = @typeInfo(Senders).@"struct".field_types;
    const count = inputs.len;
    comptime if (count < 2) @compileError("zigexec.whenAll: requires at least two senders");

    const offsets = comptime blk: {
        var starts: [count + 1]usize = undefined;
        starts[0] = 0;
        for (inputs, 0..) |S, i| starts[i + 1] = starts[i] + @typeInfo(S.Values).@"struct".field_types.len;
        break :blk starts;
    };
    const V = @import("../protocol/sender.zig").AllValues(Senders);
    return struct {
        senders: Senders,
        pub const Values = V;
        const Self = @This();
        pub const CompletionBehavior = behavior.Routes(Route, behavior.Topology.static);
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const Group = FanIn(inputs, E);
            return Group.Delivery(Group.allPossible(out));
        }

        pub fn Operation(comptime R: type) type {
            const Group = FanIn(inputs, receiver_contract.EnvOf(R));
            const synchronous = Group.all_synchronous;
            const error_sources = Group.sources(.err);
            const can_fail = error_sources != 0;
            const compete = error_sources > 1 and !Group.serialClaims(.err);
            // An empty success has nothing to move or discard. When stops
            // cannot race, one flag replaces all per-branch success flags.
            const empty = V == @Tuple(&.{}) and Group.serialClaims(.stopped);
            const remember_stop = empty and Group.any(.stopped);
            return struct {
                receiver: receivers.Receiver(V, R),
                children: Branches = undefined,
                output: V = undefined,
                results: if (empty) void else [count]bool = undefined,
                stopped: if (remember_stop) bool else void = if (remember_stop) false else {},
                bridge: Group.Bridge(R) = .{},
                claimed: if (compete) std.atomic.Value(bool) else void = if (compete) .init(false) else {},
                failure: if (can_fail) ?receivers.Receiver(V, R).Failure else void = if (can_fail) null else {},
                const Op = @This();
                const Branches = ChildTuple(Senders, Op);
                pub const deinit = if (operation.anyHook(@typeInfo(Branches).@"struct".field_types, .deinit)) releaseBranches else null;
                fn releaseBranches(self: *Op) lifetime.DeinitAllResult(*Branches) {
                    return lifetime.cleanupOperations(&self.children);
                }

                pub fn reset(self: *Op) lifetime.ResetAllResult(*Branches) {
                    self.bridge = .{};
                    if (compete) self.claimed.store(false, .monotonic);
                    if (can_fail) self.failure = null;
                    if (remember_stop) self.stopped = false;
                    return lifetime.resetOperations(&self.children);
                }

                pub fn start(self: *Op) void {
                    if (Group.stoppable)
                        self.bridge.bindParent(self.receiver.getEnv(), self, requestStop);
                    inline for (&self.children) |*child| child.start();
                    if (synchronous) return self.deliver();
                    // Make sure we have already called every `start()`.
                    self.finishOne();
                }

                fn Child(comptime i: usize) type {
                    return struct {
                        pub const __zigexec_repeated = receivers.isRepeated(R);
                        op: *Op,
                        pub fn getEnv(self: @This()) Group.ChildEnv {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), result: anytype) void {
                            const values = result catch |e| {
                                if (!empty) self.op.results[i] = false;
                                if (!can_fail) unreachable;
                                // A sole error source can publish without reading the slot.
                                const first = if (error_sources == 1)
                                    true
                                else if (compete)
                                    !self.op.claimed.swap(true, .monotonic)
                                else
                                    self.op.failure == null;
                                if (first) self.op.failure = .init(e);
                                self.op.bridge.requestStop();
                                if (comptime Group.needsArrival(i)) self.op.finishOne();
                                return;
                            };
                            if (!empty) {
                                ownership.assertDetached(&values, &self.op.children[i]);
                                // Each child writes only its own fields before signalling arrival.
                                inline for (offsets[i]..offsets[i + 1], 0..) |dst, j|
                                    self.op.output[dst] = values[j];
                                self.op.results[i] = true;
                            }
                            if (comptime Group.needsArrival(i)) self.op.finishOne();
                        }
                        pub fn setStopped(self: @This()) void {
                            if (empty) {
                                if (!remember_stop) unreachable;
                                self.op.stopped = true;
                            } else self.op.results[i] = false;
                            self.op.bridge.requestStop();
                            if (comptime Group.needsArrival(i)) self.op.finishOne();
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
                    if (empty) return;
                    inline for (self.results, 0..) |present, i| {
                        if (present) inline for (offsets[i]..offsets[i + 1]) |j| {
                            ownership.discardOwned(&self.output[j]);
                        };
                    }
                }
                fn finishOne(self: *Op) void {
                    if (!synchronous and self.bridge.release()) self.deliver();
                }
                fn deliver(self: *Op) void {
                    self.bridge.deinit();
                    if (can_fail) if (self.failure) |failure| {
                        self.discardResults();
                        return failure.deliver(self.receiver);
                    };
                    if (empty) {
                        if (remember_stop and self.stopped) return self.receiver.setStopped();
                        return self.receiver.setValue(.{});
                    }
                    inline for (self.results) |result| {
                        if (!result) {
                            self.discardResults();
                            return self.receiver.setStopped();
                        }
                    }
                    self.receiver.setValue(self.output);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (self.senders, 0..) |sender, i| receivers.connectChild(&out.children[i], sender, Operation(@TypeOf(receiver)).Child(i){ .op = out });
        }
    };
}

pub fn whenAll(senders: anytype) WhenAll(@TypeOf(senders)) {
    return .{ .senders = senders };
}
