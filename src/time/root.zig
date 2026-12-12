const std = @import("std");
const FromPull = @import("../pipeline/source.zig").FromPull;
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const traits = @import("../detail/completion_traits.zig");
const value_traits = @import("../execution/value_traits.zig");
const core = @import("../execution/protocol.zig");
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
    const has_borrowed = value_traits.borrowsOperation(Target.Values);
    return struct {
        context: Context,
        target: Target,
        limit: Limit,
        pub const Values = Target.Values;
        pub const one_shot = traits.isOneShot(Target);
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                context: Context,
                limit: Limit,
                receiver: core.TypedReceiver(Values, R),
                target: core.ConnectedChild(Target, TargetReceiver) = .{},
                timer: core.ConnectedChild(SleepUntil(Context), TimerReceiver) = .{},
                cleanup_pair: core.PairCleanup(
                    core.ConnectedChild(Target, TargetReceiver),
                    core.ConnectedChild(SleepUntil(Context), TimerReceiver),
                ) = .{},
                bridge: StopBridge(R, 3) = .{},
                winner: std.atomic.Value(Winner) = .init(.none),
                result: core.CompletionRef(Values) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                const Winner = enum(u8) { none, target, timer };
                pub const needs_cleanup = @TypeOf(@as(Op, undefined).cleanup_pair).needs_cleanup;

                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const now = Instant.now();
                    const deadline = switch (self.limit) {
                        .absolute => |instant| instant,
                        .relative => |ns| now.add(ns),
                    };
                    if (deadline.nanoseconds <= now.nanoseconds) return self.receiver.setError(error.TimedOut);
                    self.bridge.bindParent(self.receiver.getEnv().stop_token, self, cancel);
                    if (self.bridge.token().stopRequested()) {
                        self.result = .stopped;
                        self.bridge.discardRemaining(2);
                    } else {
                        self.timer.connect(sleepUntil(self.context, deadline), TimerReceiver{ .op = self });
                        self.target.start();
                        self.timer.start();
                    }
                    self.finishOne();
                }

                pub fn cleanup(self: *Op, continuation: anytype) void {
                    self.cleanup_pair.run(self, "cleanup_pair", "target", "timer", continuation);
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
                        self.result.discardValue();
                        self.result = .stopped;
                        self.winner.store(.none, .monotonic);
                    }
                    if (comptime has_borrowed) {
                        if (self.winner.load(.acquire) != .target) {
                            return self.target.cleanup(core.CleanupContinuation.init(self, publishResult));
                        }
                    }
                    self.receiver.completeRef(self.result);
                }

                fn publishResult(self: *Op) void {
                    self.receiver.completeRef(self.result);
                }

                const TargetReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) core.Env {
                        return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                    }
                    pub fn setValue(self: @This(), values: *const Values) void {
                        if (self.op.claim(.target)) {
                            self.op.result = .{ .value = values };
                            self.op.bridge.requestStop();
                        } else {
                            core.discardOwned(values);
                        }
                        self.op.finishOne();
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        if (self.op.claim(.target)) {
                            self.op.result = .{ .err = err };
                            self.op.bridge.requestStop();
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
                    pub fn getEnv(self: @This()) core.Env {
                        return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                    }
                    pub fn setValue(self: @This(), _: *const SleepUntil(Context).Values) void {
                        if (self.op.claim(.timer)) {
                            self.op.result = .{ .err = error.TimedOut };
                            self.op.bridge.requestStop();
                        }
                        self.op.finishOne();
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        if (self.op.claim(.timer)) {
                            self.op.result = .{ .err = err };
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
            out.target.connect(self.target, Op.TargetReceiver{ .op = out });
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
        pub const one_shot = traits.isOneShot(Target);
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const PlainOp = core.OperationOf(Target, core.TypedReceiver(Values, R));
            const TimedOp = core.OperationOf(Timed, core.TypedReceiver(Values, R));
            return struct {
                child: union {
                    plain: PlainOp,
                    timed: TimedOp,
                } = undefined,
                is_timed: bool = false,
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = core.needsCleanup(PlainOp) or core.needsCleanup(TimedOp);

                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (self.is_timed) self.child.timed.start() else self.child.plain.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (self.is_timed)
                        core.cleanupOperation(&self.child.timed, continuation)
                    else
                        core.cleanupOperation(&self.child.plain, continuation);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            const r = core.TypedReceiver(Values, @TypeOf(receiver)).init(receiver);
            if (self.limit) |limit| {
                out.* = .{ .child = .{ .timed = undefined }, .is_timed = true };
                core.connectChild(&out.child.timed, Timed{
                    .context = self.context,
                    .target = self.target,
                    .limit = limit,
                }, r);
            } else {
                out.* = .{ .child = .{ .plain = undefined }, .is_timed = false };
                core.connectChild(&out.child.plain, self.target, r);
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

fn Clock(comptime Context: type) type {
    return struct {
        context: Context,
        period: u64,
        deadline: ?Instant = null,
        const Self = @This();
        const Step = struct {
            clock: *Self,
            pub const Values = @Tuple(&.{?Tick});
            pub fn Operation(comptime R: type) type {
                return struct {
                    clock: *Self,
                    receiver: core.TypedReceiver(Values, R),
                    child: core.ConnectedChild(SleepUntil(Context), *Op) = .{},
                    output: Values = undefined,
                    const Op = @This();
                    pub const needs_cleanup = core.ConnectedChild(SleepUntil(Context), *Op).needs_cleanup;

                    pub fn getEnv(self: *Op) core.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        const clock = self.clock;
                        if (clock.period == 0) return self.receiver.setError(error.InvalidPeriod);
                        if (clock.deadline == null) clock.deadline = Instant.now().add(clock.period);
                        self.child.connect(sleepUntil(clock.context, clock.deadline.?), self);
                        self.child.start();
                    }
                    pub fn cleanup(self: *Op, continuation: anytype) void {
                        self.child.cleanup(continuation);
                    }
                    pub fn setValue(self: *Op, _: *const @Tuple(&.{})) void {
                        const clock = self.clock;
                        const scheduled = clock.deadline.?;
                        const missed = (Instant.now().nanoseconds -| scheduled.nanoseconds) / clock.period;
                        const advance = @as(u128, missed) * clock.period + clock.period;
                        const next = @as(u128, scheduled.nanoseconds) + advance;
                        if (next > std.math.maxInt(u64)) return self.receiver.setError(error.TimerOverflow);
                        clock.deadline = .{ .nanoseconds = @intCast(next) };
                        self.output = .{.{ .scheduled = scheduled, .missed = missed }};
                        self.receiver.setValue(&self.output);
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.receiver.setError(err);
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
        pub fn pull(self: *Self) fluent.Sender(Step) {
            return fluent.asSender(Step{ .clock = self });
        }
    };
}

pub fn Ticks(comptime Context: type) type {
    return FromPull(Clock(Context));
}

pub fn ticks(context: anytype, period: u64) Ticks(@TypeOf(context)) {
    return .{ .producer = .{ .context = context, .period = period } };
}
