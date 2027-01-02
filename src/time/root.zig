const std = @import("std");
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const completions = @import("../protocol/completion.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const fluent = @import("../execution/sender.zig");
const io_mod = @import("../io/root.zig");
const raw = @import("../io/sender.zig");
const linux = std.os.linux;

pub const Instant = struct {
    nanoseconds: u64,

    pub fn now() Instant {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS)
            @panic("CLOCK_MONOTONIC unavailable");
        return .{ .nanoseconds = @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec)) };
    }
    pub fn add(self: Instant, nanoseconds: u64) Instant {
        return .{ .nanoseconds = self.nanoseconds +| nanoseconds };
    }
};

pub const SleepFor = io_mod.SleepFor;
pub const sleepFor = io_mod.sleepFor;

pub fn SleepUntil(comptime Context: type) type {
    return fluent.Sender(raw.Sender(Context, .sleep_until));
}

pub fn sleepUntil(context: anytype, deadline: Instant) SleepUntil(@TypeOf(context)) {
    return raw.make(.sleep_until, context, .{ .sleep_until = deadline.nanoseconds });
}

const Limit = union(enum) { absolute: Instant, relative: u64 };

pub fn Deadline(comptime Context: type, comptime Target: type) type {
    return struct {
        context: Context,
        target: Target,
        limit: Limit,
        pub const Values = Target.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                context: Context,
                limit: Limit,
                receiver: receivers.Receiver(Values, R),
                target: TargetSlot = .{ .child = .{} },
                timer: TimerOp = .{},
                bridge: StopBridge(R, 3) = .{},
                winner: std.atomic.Value(Winner) = .init(.none),
                result: completions.Completion(@Tuple(&.{})) = undefined,
                const Op = @This();
                const TimerOp = child_slots.DynamicChild(SleepUntil(Context), TimerReceiver);
                const Parts = @Tuple(&.{ *TargetSlot, *TimerOp });
                pub const deinit = if (operation_contract.hasDeinit(TargetSlot) or operation_contract.hasDeinit(TimerOp)) releaseChildren else null;
                fn releaseChildren(self: *Op) lifetime.DeinitAllResult(Parts) {
                    return lifetime.cleanupOperations(.{ &self.target, &self.timer });
                }

                const TargetSlot = child_slots.Handoff(child_slots.ConnectedChild(Target, TargetReceiver), Values, receivers.isRepeated(R));
                const Winner = enum(u8) { none, target, timer };

                pub fn reset(self: *Op) lifetime.ResetAllResult(Parts) {
                    self.bridge = .{};
                    self.winner.store(.none, .monotonic);
                    return lifetime.resetOperations(.{ &self.target, &self.timer });
                }

                pub fn start(self: *Op) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const now = Instant.now();
                    const deadline = switch (self.limit) {
                        .absolute => |instant| instant,
                        .relative => |ns| now.add(ns),
                    };
                    if (deadline.nanoseconds <= now.nanoseconds) return self.receiver.setValue(error.TimedOut);
                    self.bridge.bindParent(self.receiver.getEnv(), self, cancel);
                    if (self.bridge.token().stopRequested()) {
                        self.result = .stopped;
                        self.bridge.discardRemaining(2);
                    } else {
                        self.timer.connect(sleepUntil(self.context, deadline), TimerReceiver{ .op = self });
                        self.target.child.start();
                        self.timer.start();
                    }
                    self.finishOne();
                }

                fn claim(self: *Op, branch: Winner) bool {
                    return self.winner.cmpxchgStrong(.none, branch, .acq_rel, .acquire) == null;
                }

                fn cancel(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (!self.bridge.forwardStop()) return;
                    self.finishOne();
                }

                fn finishOne(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.bridge.deinit();
                    if (self.receiver.getEnv().stop_token.stopRequested()) {
                        if (self.result == .value) ownership.discardOwned(&self.target.result);
                        self.result = .stopped;
                        self.winner.store(.none, .monotonic);
                    }
                    switch (self.result) {
                        .value => self.receiver.setValue(self.target.result),
                        .err => |err| self.receiver.setValue(err),
                        .stopped => self.receiver.setStopped(),
                    }
                }

                const TargetReceiver = struct {
                    pub const __zigexec_repeated = receivers.isRepeated(R);
                    op: *Op,
                    pub fn getEnv(self: @This()) environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken) {
                        return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                    }
                    pub fn setValue(self: @This(), outcome: anyerror!Values) void {
                        var values = outcome catch |err| {
                            if (self.op.claim(.target)) {
                                self.op.result = .{ .err = err };
                                self.op.bridge.requestStop();
                            }
                            self.op.finishOne();
                            return;
                        };
                        if (self.op.claim(.target)) {
                            ownership.assertDetached(&values, &self.op.target.child);
                            self.op.target.save(values);
                            self.op.result = .{ .value = .{} };
                            self.op.bridge.requestStop();
                        } else {
                            ownership.discardOwned(&values);
                        }
                        self.op.finishOne();
                    }
                    pub fn setStopped(self: @This()) void {
                        if (self.op.claim(.target)) {
                            self.op.result = .stopped;
                            self.op.bridge.requestStop();
                        }
                        self.op.finishOne();
                    }
                };

                const TimerReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) environment.WithToken(receiver_contract.EnvOf(R), tokens.StopToken) {
                        return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                    }
                    pub fn setValue(self: @This(), outcome: anyerror!SleepUntil(Context).Values) void {
                        _ = outcome catch |err| {
                            if (self.op.claim(.timer)) {
                                self.op.result = .{ .err = err };
                                self.op.bridge.requestStop();
                            }
                            self.op.finishOne();
                            return;
                        };
                        if (self.op.claim(.timer)) {
                            self.op.result = .{ .err = error.TimedOut };
                            self.op.bridge.requestStop();
                        }
                        self.op.finishOne();
                    }
                    pub fn setStopped(self: @This()) void {
                        if (self.op.claim(.timer)) {
                            self.op.result = .stopped;
                            self.op.bridge.requestStop();
                        }
                        self.op.finishOne();
                    }
                };
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            const Op = Operation(@TypeOf(receiver));
            out.* = .{ .context = self.context, .limit = self.limit, .receiver = .init(receiver) };
            out.target.child.connect(self.target, Op.TargetReceiver{ .op = out });
        }
    };
}

pub fn OptionalDeadline(comptime Context: type, comptime Target: type) type {
    const Timed = Deadline(Context, Target);
    return struct {
        context: Context,
        target: Target,
        limit: ?Limit,
        pub const Values = Target.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const PlainOp = operation_contract.ChildOf(Target, receivers.Receiver(Values, R));
            const TimedOp = operation_contract.ChildOf(Timed, receivers.Receiver(Values, R));
            return struct {
                child: union {
                    plain: PlainOp,
                    timed: TimedOp,
                } = undefined,
                is_timed: bool = false,
                const Op = @This();
                const Children = &[_]type{ PlainOp, TimedOp };
                const Prepare = lifetime.Visit(*Op, .reset, Children, selected);
                const Release = lifetime.Visit(*Op, .deinit, Children, selected);
                fn selected(self: *Op, comptime i: usize) ?*Children[i] {
                    if (i == 0) return if (!self.is_timed) &self.child.plain else null;
                    return if (self.is_timed) &self.child.timed else null;
                }
                pub const reset = if (operation_contract.anyHook(Children, .reset)) Prepare.run else null;

                pub fn start(self: *Op) void {
                    if (self.is_timed) self.child.timed.start() else self.child.plain.start();
                }
                pub const deinit = if (operation_contract.anyHook(Children, .deinit)) Release.run else null;
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            const r = receivers.Receiver(Values, @TypeOf(receiver)).init(receiver);
            if (self.limit) |limit| {
                out.* = .{ .child = .{ .timed = undefined }, .is_timed = true };
                receivers.connectChild(&out.child.timed, Timed{
                    .context = self.context,
                    .target = self.target,
                    .limit = limit,
                }, r);
            } else {
                out.* = .{ .child = .{ .plain = undefined }, .is_timed = false };
                receivers.connectChild(&out.child.plain, self.target, r);
            }
        }
    };
}

pub fn WithDeadline(comptime Context: type, comptime Target: type) type {
    return fluent.Sender(Deadline(Context, Target));
}
pub const WithTimeout = WithDeadline;

pub fn WithOptionalDeadline(comptime Context: type, comptime Target: type) type {
    return fluent.Sender(OptionalDeadline(Context, Target));
}
pub const WithOptionalTimeout = WithOptionalDeadline;

pub fn withDeadline(context: anytype, target: anytype, deadline: Instant) WithDeadline(@TypeOf(context), @TypeOf(target)) {
    const D = Deadline(@TypeOf(context), @TypeOf(target));
    return fluent.asSender(D{ .context = context, .target = target, .limit = .{ .absolute = deadline } });
}

pub fn withTimeout(context: anytype, target: anytype, nanoseconds: u64) WithTimeout(@TypeOf(context), @TypeOf(target)) {
    const D = Deadline(@TypeOf(context), @TypeOf(target));
    return fluent.asSender(D{ .context = context, .target = target, .limit = .{ .relative = nanoseconds } });
}

pub fn withOptionalDeadline(context: anytype, target: anytype, deadline: ?Instant) WithOptionalDeadline(@TypeOf(context), @TypeOf(target)) {
    const D = OptionalDeadline(@TypeOf(context), @TypeOf(target));
    return fluent.asSender(D{ .context = context, .target = target, .limit = if (deadline) |d| .{ .absolute = d } else null });
}

pub fn withOptionalTimeout(context: anytype, target: anytype, nanoseconds: ?u64) WithOptionalTimeout(@TypeOf(context), @TypeOf(target)) {
    const D = OptionalDeadline(@TypeOf(context), @TypeOf(target));
    return fluent.asSender(D{ .context = context, .target = target, .limit = if (nanoseconds) |ns| .{ .relative = ns } else null });
}

pub const Tick = struct { scheduled: Instant, missed: u64 };

pub fn Timer(comptime Context: type) type {
    return struct {
        context: Context,
        period: u64,
        deadline: ?Instant = null,
        const Self = @This();
        const Step = struct {
            clock: *Self,
            pub const Values = @Tuple(&.{Tick});
            pub fn Operation(comptime R: type) type {
                return struct {
                    clock: *Self,
                    receiver: receivers.Receiver(Values, R),
                    child: ChildOp = .{},
                    const Op = @This();
                    const ChildOp = child_slots.DynamicChild(SleepUntil(Context), *Op);
                    pub const deinit = lifetime.ForwardChild(Op).deinit;
                    pub const reset = lifetime.ForwardChild(Op).reset;

                    pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        const clock = self.clock;
                        if (clock.period == 0) return self.receiver.setValue(error.InvalidPeriod);
                        if (clock.deadline == null) clock.deadline = Instant.now().add(clock.period);
                        self.child.connect(sleepUntil(clock.context, clock.deadline.?), self);
                        self.child.start();
                    }
                    pub fn setValue(self: *Op, result: anyerror!@Tuple(&.{})) void {
                        _ = result catch |err| return self.receiver.setValue(err);
                        const clock = self.clock;
                        const scheduled = clock.deadline.?;
                        const missed = (Instant.now().nanoseconds -| scheduled.nanoseconds) / clock.period;
                        const advance = @as(u128, missed) * clock.period + clock.period;
                        const following = @as(u128, scheduled.nanoseconds) + advance;
                        if (following > std.math.maxInt(u64)) return self.receiver.setValue(error.TimerOverflow);
                        clock.deadline = .{ .nanoseconds = @intCast(following) };
                        self.receiver.setValue(Values{.{ .scheduled = scheduled, .missed = missed }});
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .clock = self.clock, .receiver = .init(receiver) };
            }
        };
        pub const Next = fluent.Sender(Step);
        pub fn next(self: *Self) Next {
            return fluent.asSender(Step{ .clock = self });
        }
    };
}

pub fn timer(context: anytype, period: u64) Timer(@TypeOf(context)) {
    return .{ .context = context, .period = period };
}
