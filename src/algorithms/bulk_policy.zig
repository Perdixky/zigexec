//! Explicit execution policies for bulkChunked and bulkUnchunked. The width
//! fixes the operation layout. A worker receives a range or visits its indices.
//! Reuse whenAll for cancellation, submission failures and fan-in.
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const callback_contract = @import("../protocol/callback.zig");
const callable = @import("../meta/callable.zig");
const invocation = @import("../callbacks/invoke.zig");
const types = @import("../types.zig");
const workarounds = @import("../detail/workarounds.zig");
const fluent = @import("../execution/sender.zig");
const cb = @import("../callbacks/init.zig");
const InlineScheduler = @import("../schedulers/inline.zig").InlineScheduler;

pub fn Policy(comptime Scheduler: type, comptime lanes: usize) type {
    if (lanes == 0) @compileError("zigexec.parallel: width must be positive");
    return struct {
        scheduler: Scheduler,
        pub const width = lanes;
    };
}
pub const sequenced = Policy(InlineScheduler, 1){ .scheduler = .{} };

pub fn parallel(scheduler: anytype, comptime width: usize) Policy(@TypeOf(scheduler), width) {
    return .{ .scheduler = scheduler };
}

pub fn Apply(comptime S: type, comptime P: type, comptime F: type, comptime chunked: bool) type {
    const direct = P == @TypeOf(sequenced);
    const Schedule = types.Schedule(@FieldType(P, "scheduler"));
    const Prefix = if (chunked) @Tuple(&.{ usize, usize }) else @Tuple(&.{usize});
    const Args = workarounds.TupleConcatTypeWorkaround(Prefix, S.Values);
    const Result = callback_contract.CheckedResult(F, Args, if (chunked) "bulkChunked" else "bulkUnchunked");
    if (callable.Payload(Result) != void) @compileError("bulk callback must return void or !void");
    const Lane = struct {
        callback: F,
        values: *const S.Values,
        begin: usize,
        end: usize,
        pub fn call(self: *@This()) Result {
            if (chunked) {
                if (self.begin != self.end)
                    return invocation.invokeStored(&self.callback, .{ self.begin, self.end } ++ self.values.*);
            } else {
                for (self.begin..self.end) |i| {
                    const result = invocation.invokeStored(&self.callback, .{i} ++ self.values.*);
                    if (@typeInfo(Result) == .error_union) try result;
                }
            }
        }
    };
    const Task = types.Then(Schedule, Lane, .{});
    const LaneTypes: [P.width]type = @splat(Task);
    const Group = if (P.width == 1) Task else types.WhenAll(LaneTypes);
    return struct {
        sender: S,
        policy: P,
        count: usize,
        callback: F,
        pub const Values = S.Values;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.Topology.combine, &.{ S, Group }));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const next = behavior.Follow(behavior.ChannelOf(S, E, .value), behavior.ChannelOf(Group, E, out));
            // The empty range bypasses the worker group on success too.
            return behavior.Either(behavior.ChannelOf(S, E, out), next);
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                policy: P,
                count: usize,
                callback: F,
                values: if (direct) void else Values = undefined,
                child: ChildOp = undefined,
                group: if (direct) void else GroupOp = if (direct) {} else .{},
                const Op = @This();
                const GroupOp = child_slots.DynamicChild(Group, Joined);
                const ChildOp = operation_contract.ChildOf(S, *Op);
                const Parts = @Tuple(&.{ *GroupOp, *ChildOp });
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = if (direct) lifetime.ForwardChild(Op).deinit else if (operation_contract.hasDeinit(GroupOp) or operation_contract.hasDeinit(ChildOp)) releaseChildren else null;
                pub const reset = if (direct) lifetime.ForwardChild(Op).reset else if (operation_contract.hasReset(GroupOp) or operation_contract.hasReset(ChildOp)) resetChildren else null;
                fn releaseChildren(self: *Op) lifetime.DeinitAllResult(Parts) {
                    return lifetime.cleanupOperations(.{ &self.group, &self.child });
                }
                fn resetChildren(self: *Op) lifetime.ResetAllResult(Parts) {
                    return lifetime.resetOperations(.{ &self.group, &self.child });
                }

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    // No partitions and no scheduler submission for an empty range.
                    if (self.count == 0) return self.receiver.setValue(values);
                    ownership.assertDetached(&values, &self.child);
                    if (direct) return self.runSequenced(values);
                    self.values = values;
                    var tasks: @Tuple(&LaneTypes) = undefined;
                    const size = self.count / P.width;
                    const extra = self.count % P.width;
                    var begin: usize = 0;
                    inline for (&tasks, 0..) |*task, i| {
                        const end = begin + size + @as(usize, @intFromBool(i < extra));
                        task.* = fluent.asSender(self.policy.scheduler.schedule()).then(Lane, .{
                            .callback = self.callback,
                            .values = &self.values,
                            .begin = begin,
                            .end = end,
                        });
                        begin = end;
                    }
                    const group = if (P.width == 1) tasks[0] else fluent.asSender(@import("when_all.zig").whenAll(tasks));
                    self.group.connect(group, Joined{ .op = self });
                    self.group.start();
                }
                fn runSequenced(self: *Op, input: Values) void {
                    // One inline submission polls once and gets a fresh callback each round.
                    var values = input;
                    if (self.getEnv().stop_token.stopRequested()) {
                        ownership.discardOwned(&values);
                        return self.receiver.setStopped();
                    }
                    var lane = Lane{ .callback = self.callback, .values = &values, .begin = 0, .end = self.count };
                    const outcome = lane.call();
                    if (@typeInfo(Result) == .error_union) outcome catch |err| {
                        ownership.discardOwned(&values);
                        return self.receiver.setValue(err);
                    };
                    self.receiver.setValue(values);
                }
                const Joined = struct {
                    op: *Op,
                    pub fn getEnv(self: Joined) receiver_contract.EnvOf(R) {
                        return self.op.getEnv();
                    }
                    pub fn setValue(self: Joined, result: anytype) void {
                        _ = result catch |err| {
                            ownership.discardOwned(&self.op.values);
                            self.op.receiver.setValue(err);
                            return;
                        };
                        self.op.receiver.setValue(self.op.values);
                    }
                    pub fn setStopped(self: Joined) void {
                        ownership.discardOwned(&self.op.values);
                        self.op.receiver.setStopped();
                    }
                };
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .policy = self.policy, .count = self.count, .callback = self.callback, .receiver = .init(receiver) };
            receivers.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn bulkChunked(input: anytype, policy: anytype, count: usize, comptime callback: anytype, args: anytype) types.BulkChunked(@TypeOf(input), @TypeOf(policy), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .inner = .{ .sender = input, .policy = policy, .count = count, .callback = cb.init(callback, args) } };
}
pub fn bulkUnchunked(input: anytype, policy: anytype, count: usize, comptime callback: anytype, args: anytype) types.BulkUnchunked(@TypeOf(input), @TypeOf(policy), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .inner = .{ .sender = input, .policy = policy, .count = count, .callback = cb.init(callback, args) } };
}
