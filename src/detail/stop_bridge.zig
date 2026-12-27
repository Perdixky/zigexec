//! Reference-counted StopSource that forwards an enclosing StopToken without
//! racing destruction against concurrent stop callbacks.
const std = @import("std");
const c = @import("../execution/protocol.zig");
const retainUnlessDone = @import("lifetime.zig").retainUnlessDone;

/// A null count leaves delivery to the start frame. Its owner must detach
/// the parent callback before delivering, even when all children are inline.
pub fn StopBridge(comptime R: type, comptime initial_count: ?usize) type {
    return struct {
        stop: c.StopSource = .{},
        parent: c.StopCallbackFor(R) = .{},
        remaining: if (initial_count == null) void else std.atomic.Value(usize) = if (initial_count) |n| .init(n) else {},
        const Self = @This();

        pub fn token(self: *Self) c.StopToken {
            return self.stop.token();
        }
        pub fn bindParent(self: *Self, env: c.EnvOf(R), context: *anyopaque, on_stop: *const fn (*anyopaque) void) void {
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
            return self.remaining.fetchSub(1, .acq_rel) == 1;
        }
        pub fn deinit(self: *Self) void {
            self.parent.deinit();
            self.stop.deinit();
        }
    };
}
