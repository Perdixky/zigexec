//! A loop can keep a registration on its stop token across many operations.
//! The first live subscriber gets the slot. Overlapping subscribers register
//! independently, including custom senders that share an environment.
const std = @import("std");
const stop = @import("stop.zig");

pub const Slot = struct {
    parent: stop.StopCallback = .{},
    state: std.atomic.Value(State) = .init(.unbound),
    context: *anyopaque = undefined,
    function: *const fn (*anyopaque) void = undefined,

    const State = enum(u8) { unbound, idle, installing, active, canceling, stopped };
    const Self = @This();

    // A backend may complete synchronously in cancel(). Its completion can
    // clear and destroy the slot on this very thread. Keep this bookkeeping
    // on the canceling stack, off the submission path.
    const Invocation = struct { slot: ?*Self, previous: ?*Invocation };
    threadlocal var current: ?*Invocation = null;

    pub const Install = enum { installed, busy, stopped };

    /// Claim the payload before writing it. A concurrent stop, including one
    /// delivered inline by parent.init, can only mark an installer stopped.
    pub fn install(self: *Self, token: stop.StopToken, context: *anyopaque, function: *const fn (*anyopaque) void) Install {
        var state = self.state.load(.acquire);
        while (true) {
            switch (state) {
                .unbound, .idle => {},
                .installing, .active => return .busy,
                .canceling, .stopped => return .stopped,
            }
            state = self.state.cmpxchgStrong(state, .installing, .acq_rel, .acquire) orelse break;
        }
        if (state == .unbound) self.parent.init(token, self, onStop);
        std.debug.assert(self.parent.source == token.source);
        self.context = context;
        self.function = function;
        if (self.state.cmpxchgStrong(.installing, .active, .release, .acquire) != null) return .stopped;
        return .installed;
    }

    fn onStop(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.cancel();
    }

    pub fn deinit(self: *Self) void {
        self.parent.deinit();
    }

    /// Remove the current operation. The common path is one atomic CAS. A
    /// concurrent cancellation is rare and waits only for its nonblocking
    /// callback to return.
    pub fn clear(self: *Self) void {
        while (true) {
            switch (self.state.load(.acquire)) {
                .unbound, .idle, .installing => unreachable,
                .stopped => return,
                .active => if (self.state.cmpxchgStrong(.active, .idle, .acq_rel, .acquire) == null) return,
                .canceling => {
                    var cursor = current;
                    while (cursor) |invocation| : (cursor = invocation.previous) {
                        if (invocation.slot == self) {
                            invocation.slot = null;
                            self.state.store(.stopped, .release);
                            return;
                        }
                    }
                    std.atomic.spinLoopHint();
                },
            }
        }
    }

    /// Called by the one parent StopCallback. Retry if install or clear
    /// changes the state between observing it and claiming cancellation.
    fn cancel(self: *Self) void {
        var state = self.state.load(.acquire);
        while (true) {
            const next: State = switch (state) {
                .unbound => unreachable,
                .installing, .idle => .stopped,
                .active => .canceling,
                .canceling, .stopped => return,
            };
            state = self.state.cmpxchgStrong(state, next, .acq_rel, .acquire) orelse break;
        }
        if (state != .active) return;
        var invocation: Invocation = .{ .slot = self, .previous = current };
        current = &invocation;
        defer current = invocation.previous;
        self.function(self.context);
        if (invocation.slot) |slot| slot.state.store(.stopped, .release);
    }
};

const Env = @import("../execution/environment.zig").Env;

fn count(ctx: *anyopaque) void {
    const n: *usize = @ptrCast(@alignCast(ctx));
    n.* += 1;
}

test "a disabled token never binds a slot or a callback" {
    var slot: Slot = .{};
    var cb: stop.StopCallback = .{};
    var calls: usize = 0;
    const env = Env{ .cancel_slot = &slot };
    try std.testing.expect(cb.initIn(env, &calls, count));
    cb.deinit();
    const shield = env.withStopToken(@import("../execution/environment.zig").NeverStopToken{});
    try std.testing.expect(shield.cancel_slot == null);
    try std.testing.expect(cb.initIn(shield, &calls, count));
    cb.deinit();
    try std.testing.expect(slot.state.load(.acquire) == .unbound);
    try std.testing.expectEqual(0, calls);
}

test "overlapping subscribers detach independently and the next round reuses the parent" {
    var source: stop.StopSource = .{};
    defer source.deinit();
    var slot: Slot = .{};
    defer slot.deinit();
    const env = Env{ .stop_token = source.token(), .cancel_slot = &slot };
    var calls = [_]usize{ 0, 0, 0 };
    var first: stop.StopCallback = .{};
    var second: stop.StopCallback = .{};
    defer second.deinit();
    try std.testing.expect(source.callbacks.first == null);
    try std.testing.expect(first.initIn(env, &calls[0], count));
    try std.testing.expect(second.initIn(env, &calls[1], count));
    try std.testing.expect(first.state == .shared and second.state == .registered);
    first.deinit();
    try std.testing.expect(slot.parent.state == .registered);
    try std.testing.expect(first.initIn(env, &calls[2], count));
    defer first.deinit();
    try std.testing.expect(first.state == .shared);
    try std.testing.expect(source.requestStop());
    try std.testing.expectEqual([_]usize{ 0, 1, 1 }, calls);
}

test "pre-stopped and between-round cancellation prevent installation" {
    for ([_]bool{ false, true }) |before_first| {
        var source: stop.StopSource = .{};
        defer source.deinit();
        var slot: Slot = .{};
        defer slot.deinit();
        var calls: usize = 0;
        var cb: stop.StopCallback = .{};
        const env = Env{ .stop_token = source.token(), .cancel_slot = &slot };
        if (!before_first) {
            try std.testing.expect(cb.initIn(env, &calls, count));
            cb.deinit();
        }
        try std.testing.expect(source.requestStop());
        try std.testing.expect(!cb.initIn(env, &calls, count));
        try std.testing.expectEqual(0, calls);
    }
}

test "cancellation can destroy the registration and its slot inline" {
    const Owner = struct {
        slot: Slot = .{},
        registration: stop.StopCallback = .{},
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.registration.deinit();
            self.slot.deinit();
            std.testing.allocator.destroy(self);
        }
    };
    var source: stop.StopSource = .{};
    defer source.deinit();
    const owner = try std.testing.allocator.create(Owner);
    owner.* = .{};
    try std.testing.expect(owner.registration.initIn(Env{ .stop_token = source.token(), .cancel_slot = &owner.slot }, owner, Owner.cancel));
    try std.testing.expect(source.requestStop());
}

test "a stop racing the first install is either delivered or observed before submission" {
    const Race = struct {
        fn request(source: *stop.StopSource) void {
            _ = source.requestStop();
        }
    };
    for (0..64) |_| {
        var source: stop.StopSource = .{};
        defer source.deinit();
        var slot: Slot = .{};
        defer slot.deinit();
        var calls: usize = 0;
        var cb: stop.StopCallback = .{};
        const env = Env{ .stop_token = source.token(), .cancel_slot = &slot };
        const thread = try std.Thread.spawn(.{}, Race.request, .{&source});
        const installed = cb.initIn(env, &calls, count);
        thread.join();
        cb.deinit();
        try std.testing.expectEqual(@as(usize, @intFromBool(installed)), calls);
    }
}

test "simultaneous installations share one slot and still cancel both targets" {
    const Subscriber = struct {
        callback: stop.StopCallback = .{},
        calls: usize = 0,
        fn attach(self: *@This(), env: Env) void {
            if (!self.callback.initIn(env, &self.calls, count)) unreachable;
        }
    };
    for (0..32) |_| {
        var source: stop.StopSource = .{};
        defer source.deinit();
        var slot: Slot = .{};
        defer slot.deinit();
        const env = Env{ .stop_token = source.token(), .cancel_slot = &slot };
        var a: Subscriber = .{};
        defer a.callback.deinit();
        var b: Subscriber = .{};
        defer b.callback.deinit();
        const thread = try std.Thread.spawn(.{}, Subscriber.attach, .{ &a, env });
        b.attach(env);
        thread.join();
        try std.testing.expect((a.callback.state == .shared) != (b.callback.state == .shared));
        try std.testing.expect(source.requestStop());
        try std.testing.expectEqual(1, a.calls);
        try std.testing.expectEqual(1, b.calls);
    }
}
