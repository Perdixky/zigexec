const std = @import("std");
const tokens = @import("stop_token.zig");
const StopToken = tokens.StopToken;
const canonicalToken = tokens.canonicalToken;
const NeverStopToken = tokens.NeverStopToken;
const CancelSlot = @import("../cancellation/slot.zig").Slot;
const StartScheduler = @import("../schedulers/start_scheduler.zig");

/// The pre-existing runtime environment types remain available at boundaries
/// such as readEnv(), whose value type is independent of the receiver.
pub const Env = Environment(StopToken, StartScheduler);
pub const UnstoppableEnv = Environment(NeverStopToken, StartScheduler);

pub fn StartSchedulerOf(comptime E: type) type {
    if (E == void or !@hasField(E, "start_scheduler")) return StartScheduler;
    return SchedulerType(@FieldType(E, "start_scheduler"));
}

fn SchedulerType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .null => StartScheduler,
        .optional => |o| o.child,
        else => T,
    };
}

pub fn WithToken(comptime E: type, comptime Token: type) type {
    return if (E == void) void else Environment(Token, StartSchedulerOf(E));
}

pub fn WithScheduler(comptime E: type, comptime Scheduler: type) type {
    return if (E == void) void else Environment(@FieldType(E, "stop_token"), Scheduler);
}

pub fn Environment(comptime Token: type, comptime Scheduler: type) type {
    return struct {
        allocator: ?std.mem.Allocator = null,
        scheduler_allocator: ?std.mem.Allocator = null,
        start_scheduler: ?Scheduler = null,
        stop_token: Token = .{},
        cancel_slot: ?*CancelSlot = null,
        const Self = @This();

        pub fn getStartScheduler(self: Self) error{MissingStartScheduler}!Scheduler {
            return self.start_scheduler orelse error.MissingStartScheduler;
        }
        pub fn getSchedulerAllocator(self: Self) error{MissingAllocator}!std.mem.Allocator {
            return self.scheduler_allocator orelse self.getAllocator();
        }
        pub fn getAllocator(self: Self) error{MissingAllocator}!std.mem.Allocator {
            return self.allocator orelse error.MissingAllocator;
        }
        pub fn withStopToken(self: Self, token: anytype) Environment(if (@TypeOf(token) == NeverStopToken) NeverStopToken else StopToken, Scheduler) {
            const next = canonicalToken(token);
            // A slot forwards exactly the token its parent registered. A
            // merged or shielded environment needs its own registration.
            const same_source = Token == StopToken and @TypeOf(next) == StopToken and self.stop_token.source == next.source;
            return .{
                .allocator = self.allocator,
                .scheduler_allocator = self.scheduler_allocator,
                .start_scheduler = self.start_scheduler,
                .stop_token = next,
                .cancel_slot = if (same_source) self.cancel_slot else null,
            };
        }
        pub fn withStartScheduler(self: Self, scheduler: anytype) Environment(Token, SchedulerType(@TypeOf(scheduler))) {
            return .{
                .allocator = self.allocator,
                .scheduler_allocator = self.scheduler_allocator,
                .start_scheduler = scheduler,
                .stop_token = self.stop_token,
                .cancel_slot = self.cancel_slot,
            };
        }
        pub fn toDynamic(self: Self) Env {
            const scheduler: ?StartScheduler = if (Scheduler == StartScheduler)
                self.start_scheduler
            else if (self.start_scheduler) |s| StartScheduler.init(s) else null;
            return .{
                .allocator = self.allocator,
                .scheduler_allocator = self.scheduler_allocator,
                .start_scheduler = scheduler,
                .stop_token = if (Token == NeverStopToken) .{} else self.stop_token,
                .cancel_slot = self.cancel_slot,
            };
        }
        pub fn withCancelSlot(self: Self, slot: ?*CancelSlot) Self {
            var result = self;
            result.cancel_slot = slot;
            return result;
        }
    };
}

/// Struct-literal convenience retains both the token and scheduler types.
pub fn Normalize(comptime E: type) type {
    return Environment(if (!@hasField(E, "stop_token") or @FieldType(E, "stop_token") == NeverStopToken) NeverStopToken else StopToken, StartSchedulerOf(E));
}

pub fn normalize(env: anytype) Normalize(@TypeOf(env)) {
    const E = @TypeOf(env);
    inline for (@typeInfo(E).@"struct".field_names) |name| {
        if (!@hasField(Normalize(E), name)) @compileError("zigexec: unknown environment field: " ++ name);
    }
    var result: Normalize(E) = .{};
    inline for (@typeInfo(Normalize(E)).@"struct".field_names) |name| {
        if (@hasField(E, name)) {
            @field(result, name) = if (comptime std.mem.eql(u8, name, "stop_token")) canonicalToken(env.stop_token) else @field(env, name);
        }
    }
    return result;
}
