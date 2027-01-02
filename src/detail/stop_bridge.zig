//! Reference-counted StopSource that forwards an enclosing StopToken without
//! racing destruction against concurrent stop callbacks.
const std = @import("std");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const receivers = @import("../execution/receiver.zig");
const retainUnlessDone = @import("lifetime.zig").retainUnlessDone;

/// A null count leaves delivery to the start frame. Its owner must detach
/// the parent callback before delivering, even when all children are inline.
pub fn StopBridge(comptime R: type, comptime initial_count: ?usize) type {
    return FanInBridge(R, initial_count, false);
}

/// Fan-in can prove that every outstanding reference is owned by one thread.
/// The stop source itself is still shared with any thread observing a token.
pub fn FanInBridge(comptime R: type, comptime initial_count: ?usize, comptime local: bool) type {
    const Count = if (initial_count == null) void else if (local) usize else std.atomic.Value(usize);
    return struct {
        stop: tokens.StopSource = .{},
        parent: receivers.StopCallbackFor(R) = .{},
        remaining: Count = if (initial_count) |n| (if (local) n else .init(n)) else {},
        const Self = @This();

        pub fn token(self: *Self) tokens.StopToken {
            return self.stop.token();
        }
        pub fn bindParent(self: *Self, env: receiver_contract.EnvOf(R), context: *anyopaque, on_stop: *const fn (*anyopaque) void) void {
            if (!self.parent.initIn(env, context, on_stop)) on_stop(context);
        }
        pub fn requestStop(self: *Self) void {
            _ = self.stop.requestStop();
        }
        pub fn forwardStop(self: *Self) bool {
            if (!retainUnlessDone(&self.remaining)) return false;
            _ = self.stop.requestStop();
            return true;
        }
        pub fn discardRemaining(self: *Self, count: usize) void {
            _ = self.remaining.fetchSub(count, .acq_rel);
        }
        pub fn release(self: *Self) bool {
            if (local) {
                self.remaining -= 1;
                return self.remaining == 0;
            }
            return self.remaining.fetchSub(1, .acq_rel) == 1;
        }
        pub fn deinit(self: *Self) void {
            self.parent.deinit();
            self.stop.deinit();
        }
    };
}
