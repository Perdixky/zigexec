//! Reference-counted StopSource that forwards an enclosing StopToken without
//! racing destruction against concurrent stop callbacks.
const std = @import("std");
const c = @import("../execution/protocol.zig");
const retainUnlessDone = @import("lifetime.zig").retainUnlessDone;

pub fn StopBridge(comptime R: type, comptime initial_count: usize) type {
    return struct {
        stop: c.StopSource = .{},
        parent: c.StopCallbackFor(R) = .{},
        remaining: std.atomic.Value(usize) = .init(initial_count),
        const Self = @This();

        pub fn token(self: *Self) c.StopToken {
            return self.stop.token();
        }
        pub fn bindParent(self: *Self, parent_token: anytype, context: *anyopaque, on_stop: *const fn (*anyopaque) void) void {
            self.parent.init(parent_token, context, on_stop);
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
