const std = @import("std");
const ex = @import("../root.zig");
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
    const Branches = struct { target: Target, timer: SleepUntil(Context) };
    const Race = ex.WhenAny(Branches);
    return struct {
        context: Context,
        target: Target,
        limit: Limit,
        pub const Values = Target.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                child: ex.meta.OperationOf(Race, *Op) = undefined,
                connected: bool = false,
                receiver: ex.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) ex.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const now = Instant.now();
                    const deadline = switch (self.sender.limit) {
                        .absolute => |instant| instant,
                        .relative => |ns| now.add(ns),
                    };
                    if (deadline.nanoseconds <= now.nanoseconds) return self.receiver.setError(error.TimedOut);
                    const race: Race = ex.whenAny(Branches{ .target = self.sender.target, .timer = sleepUntil(self.sender.context, deadline) });
                    core.connectChild(&self.child, race, self);
                    self.connected = true;
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (self.connected) ex.cleanupOperation(&self.child, continuation) else continuation.run();
                }
                pub fn setValue(self: *Op, value: *const Race.Values) void {
                    switch (value[0]) {
                        .target => |result| {
                            self.output = result;
                            self.receiver.setValue(&self.output);
                        },
                        .timer => self.receiver.setError(error.TimedOut),
                    }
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

pub fn withDeadline(context: anytype, target: anytype, deadline: Instant) WithDeadline(@TypeOf(context), @TypeOf(target)) {
    const D = Deadline(@TypeOf(context), @TypeOf(target));
    return ex.asSender(D{ .context = context, .target = target, .limit = .{ .absolute = deadline } });
}

pub fn withTimeout(context: anytype, target: anytype, nanoseconds: u64) WithTimeout(@TypeOf(context), @TypeOf(target)) {
    const D = Deadline(@TypeOf(context), @TypeOf(target));
    return ex.asSender(D{ .context = context, .target = target, .limit = .{ .relative = nanoseconds } });
}

pub const Tick = struct { scheduled: Instant, missed: u64 };

fn Clock(comptime Context: type) type {
    return struct {
        context: Context,
        period: u64,
        deadline: ?Instant = null,
        const Self = @This();
        const Count = struct {
            clock: *Self,
            pub fn call(self: @This()) !?Tick {
                const clock = self.clock;
                const scheduled = clock.deadline.?;
                const missed = (Instant.now().nanoseconds -| scheduled.nanoseconds) / clock.period;
                const advance = @as(u128, missed) * clock.period + clock.period;
                const next = @as(u128, scheduled.nanoseconds) + advance;
                if (next > std.math.maxInt(u64)) return error.TimerOverflow;
                clock.deadline = .{ .nanoseconds = @intCast(next) };
                return .{ .scheduled = scheduled, .missed = missed };
            }
        };
        pub fn pull(self: *Self) SleepUntil(Context).Then(Count) {
            if (self.deadline == null) self.deadline = Instant.now().add(self.period);
            return sleepUntil(self.context, self.deadline.?).then(Count, .{self});
        }
    };
}

pub fn Ticks(comptime Context: type) type {
    return ex.seq.Pull(Clock(Context));
}

pub fn ticks(context: anytype, period: u64) !Ticks(@TypeOf(context)) {
    if (period == 0) return error.InvalidPeriod;
    return .{ .producer = .{ .context = context, .period = period } };
}
