//! Explicit execution policies for bulkChunked and bulkUnchunked. The width
//! fixes the operation layout. A worker receives a range or visits its indices.
//! Reuse whenAll for cancellation, submission failures and fan-in.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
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
    const Schedule = types.Schedule(@FieldType(P, "scheduler"));
    const Prefix = if (chunked) @Tuple(&.{ usize, usize }) else @Tuple(&.{usize});
    const Args = workarounds.tupleConcatTypeWorkaround(Prefix, S.Values);
    const Result = c.CheckedResult(F, Args, if (chunked) "bulkChunked" else "bulkUnchunked");
    if (c.Payload(Result) != void) @compileError("bulk callback must return void or !void");
    const Lane = struct {
        callback: F,
        values: *const S.Values,
        begin: usize,
        end: usize,
        pub fn call(self: *@This()) Result {
            if (chunked) {
                if (self.begin != self.end)
                    return c.invokeStored(&self.callback, .{ self.begin, self.end } ++ self.values.*);
            } else {
                for (self.begin..self.end) |i| {
                    const result = c.invokeStored(&self.callback, .{i} ++ self.values.*);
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
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            return behaviour.chain(&.{ S, Group }, E);
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{ "group", "child" };
                deinit_state: c.DeinitStorage(.{ c.DynamicChild(Group, Joined), c.OperationOf(S, *Op) }) = .{},
                receiver: c.TypedReceiver(Values, R),
                policy: P,
                count: usize,
                callback: F,
                values: c.ValueRef(Values) = undefined,
                child: c.OperationOf(S, *Op) = undefined,
                group: c.DynamicChild(Group, Joined) = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                pub fn getEnv(self: *Op) c.EnvOf(R) {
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
                    self.values = values;
                    var tasks: @Tuple(&LaneTypes) = undefined;
                    const size = self.count / P.width;
                    const extra = self.count % P.width;
                    var begin: usize = 0;
                    inline for (&tasks, 0..) |*task, i| {
                        const end = begin + size + @as(usize, @intFromBool(i < extra));
                        task.* = fluent.asSender(self.policy.scheduler.schedule()).then(Lane, .{
                            .callback = self.callback,
                            .values = values,
                            .begin = begin,
                            .end = end,
                        });
                        begin = end;
                    }
                    const group = if (P.width == 1) tasks[0] else fluent.asSender(@import("when_all.zig").whenAll(tasks));
                    self.group.connect(group, Joined{ .op = self });
                    self.group.start();
                }
                const Joined = struct {
                    op: *Op,
                    pub fn getEnv(self: Joined) c.EnvOf(R) {
                        return self.op.getEnv();
                    }
                    pub fn setValue(self: Joined, result: anytype) void {
                        _ = result catch |err| {
                            c.discardOwned(self.op.values);
                            self.op.receiver.setValue(err);
                            return;
                        };
                        self.op.receiver.setValue(self.op.values);
                    }
                    pub fn setStopped(self: Joined) void {
                        c.discardOwned(self.op.values);
                        self.op.receiver.setStopped();
                    }
                };
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .policy = self.policy, .count = self.count, .callback = self.callback, .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn bulkChunked(input: anytype, policy: anytype, count: usize, comptime callback: anytype, args: anytype) types.BulkChunked(@TypeOf(input), @TypeOf(policy), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .inner = .{ .sender = input, .policy = policy, .count = count, .callback = cb.init(callback, args) } };
}
pub fn bulkUnchunked(input: anytype, policy: anytype, count: usize, comptime callback: anytype, args: anytype) types.BulkUnchunked(@TypeOf(input), @TypeOf(policy), cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .inner = .{ .sender = input, .policy = policy, .count = count, .callback = cb.init(callback, args) } };
}
