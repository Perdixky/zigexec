const std = @import("std");
const ex = @import("../root.zig");
const FromPull = @import("../pipeline/source.zig").FromPull;
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const core = @import("../execution/protocol.zig");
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

pub const SleepFor = ex.io.SleepFor;
pub const sleepFor = ex.io.sleepFor;

pub fn SleepUntil(comptime Context: type) type {
    return ex.Sender(raw.Sender(Context, .sleep_until));
}

pub fn sleepUntil(context: anytype, deadline: Instant) SleepUntil(@TypeOf(context)) {
    return raw.make(.sleep_until, context, .{ .sleep_until = deadline.nanoseconds });
}

const Limit = union(enum) { absolute: Instant, relative: u64 };

pub fn Deadline(comptime Context: type, comptime Target: type) type {
    const Expired = struct {
        pub fn call(_: @This()) ex.JustError(@typeInfo(Target.Values).@"struct".field_types) {
            return ex.justError(Target.Values, error.TimedOut);
        }
    };
    const Branches = struct { target: Target, timer: SleepUntil(Context).LetValue(Expired, .{}) };
    const Race = ex.WhenAny(Branches);
    return struct {
        context: Context,
        target: Target,
        limit: Limit,
        pub const Values = Target.Values;
        pub const one_shot = @import("../detail/completion_traits.zig").isOneShot(Target);
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                child: ex.meta.OperationOf(Race, *Op) = undefined,
                connected: bool = false,
                receiver: ex.TypedReceiver(Values, R),
                started: StartGuard = .{},
                const Op = @This();

                pub fn getEnv(self: *Op) ex.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const now = Instant.now();
                    const deadline = switch (self.sender.limit) {
                        .absolute => |instant| instant,
                        .relative => |ns| now.add(ns),
                    };
                    if (deadline.nanoseconds <= now.nanoseconds) return self.receiver.setError(error.TimedOut);
                    const race: Race = ex.whenAny(Branches{ .target = self.sender.target, .timer = sleepUntil(self.sender.context, deadline).letValue(Expired, .{}) });
                    core.connectChild(&self.child, race, self);
                    self.connected = true;
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (self.connected) ex.cleanupOperation(&self.child, continuation) else continuation.run();
                }
                pub fn setValue(self: *Op, value: *const Race.Values) void {
                    self.receiver.setValue(value);
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn OptionalDeadline(comptime Context: type, comptime Target: type) type {
    const Timed = WithDeadline(Context, Target);
    return struct {
        context: Context,
        target: Target,
        limit: ?Limit,
        pub const Values = Target.Values;
        pub const one_shot = @import("../detail/completion_traits.zig").isOneShot(Target);
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: ex.TypedReceiver(Values, R),
                child: union {
                    plain: ex.meta.OperationOf(Target, *Op),
                    timed: ex.meta.OperationOf(Timed, *Op),
                } = undefined,
                mode: enum(u8) { idle, plain, timed } = .idle,
                started: StartGuard = .{},
                const Op = @This();

                pub fn getEnv(self: *Op) ex.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (self.sender.limit) |limit| {
                        self.child = .{ .timed = undefined };
                        core.connectChild(&self.child.timed, ex.asSender(Deadline(Context, Target){
                            .context = self.sender.context,
                            .target = self.sender.target,
                            .limit = limit,
                        }), self);
                        self.mode = .timed;
                        self.child.timed.start();
                    } else {
                        self.child = .{ .plain = undefined };
                        core.connectChild(&self.child.plain, self.sender.target, self);
                        self.mode = .plain;
                        self.child.plain.start();
                    }
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    switch (self.mode) {
                        .idle => continuation.run(),
                        .plain => ex.cleanupOperation(&self.child.plain, continuation),
                        .timed => ex.cleanupOperation(&self.child.timed, continuation),
                    }
                }
                pub fn setValue(self: *Op, value: *const Values) void {
                    self.receiver.setValue(value);
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn WithDeadline(comptime Context: type, comptime Target: type) type {
    return ex.Sender(Deadline(Context, Target));
}
pub const WithTimeout = WithDeadline;

pub fn WithOptionalDeadline(comptime Context: type, comptime Target: type) type {
    return ex.Sender(OptionalDeadline(Context, Target));
}
pub const WithOptionalTimeout = WithOptionalDeadline;

pub fn withDeadline(context: anytype, target: anytype, deadline: Instant) WithDeadline(@TypeOf(context), @TypeOf(target)) {
    const D = Deadline(@TypeOf(context), @TypeOf(target));
    return ex.asSender(D{ .context = context, .target = target, .limit = .{ .absolute = deadline } });
}

pub fn withTimeout(context: anytype, target: anytype, nanoseconds: u64) WithTimeout(@TypeOf(context), @TypeOf(target)) {
    const D = Deadline(@TypeOf(context), @TypeOf(target));
    return ex.asSender(D{ .context = context, .target = target, .limit = .{ .relative = nanoseconds } });
}

pub fn withOptionalDeadline(context: anytype, target: anytype, deadline: ?Instant) WithOptionalDeadline(@TypeOf(context), @TypeOf(target)) {
    const D = OptionalDeadline(@TypeOf(context), @TypeOf(target));
    return ex.asSender(D{ .context = context, .target = target, .limit = if (deadline) |d| .{ .absolute = d } else null });
}

pub fn withOptionalTimeout(context: anytype, target: anytype, nanoseconds: ?u64) WithOptionalTimeout(@TypeOf(context), @TypeOf(target)) {
    const D = OptionalDeadline(@TypeOf(context), @TypeOf(target));
    return ex.asSender(D{ .context = context, .target = target, .limit = if (nanoseconds) |ns| .{ .relative = ns } else null });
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
            pub const Values = ex.Values(.{?Tick});
            pub fn Operation(comptime R: type) type {
                return struct {
                    clock: *Self,
                    receiver: ex.TypedReceiver(Values, R),
                    child: ex.meta.OperationOf(SleepUntil(Context), *Op) = undefined,
                    connected: bool = false,
                    output: Values = undefined,
                    const Op = @This();

                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        const clock = self.clock;
                        if (clock.period == 0) return self.receiver.setError(error.InvalidPeriod);
                        if (clock.deadline == null) clock.deadline = Instant.now().add(clock.period);
                        core.connectChild(&self.child, sleepUntil(clock.context, clock.deadline.?), self);
                        self.connected = true;
                        self.child.start();
                    }
                    pub fn cleanup(self: *Op, continuation: anytype) void {
                        if (self.connected) ex.cleanupOperation(&self.child, continuation) else continuation.run();
                    }
                    pub fn setValue(self: *Op, _: *const ex.Values(.{})) void {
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
        pub fn pull(self: *Self) ex.Sender(Step) {
            return ex.asSender(Step{ .clock = self });
        }
    };
}

pub fn Ticks(comptime Context: type) type {
    return FromPull(Clock(Context));
}

pub fn ticks(context: anytype, period: u64) Ticks(@TypeOf(context)) {
    return .{ .producer = .{ .context = context, .period = period } };
}
