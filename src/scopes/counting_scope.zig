//! SimpleCountingScope plus cooperative cancellation. Stop does not close.
const Core = @import("core.zig").Core(true);
const StopSource = @import("../cancellation/stop.zig").StopSource;
const with_stop_token = @import("../algorithms/with_stop_token.zig");
const fluent = @import("../execution/sender.zig");
const Self = @This();

core: Core = .{},
stop: StopSource = .{},

pub const max_associations = Core.max_associations;
pub const Association = Core.Association;
pub const Join = Core.Join;

pub const Token = struct {
    scope: *Self,
    pub fn Wrap(comptime S: type) type {
        return fluent.Sender(with_stop_token.WithStopToken(S));
    }
    pub fn wrap(self: @This(), sender: anytype) Wrap(@TypeOf(sender)) {
        return fluent.asSender(with_stop_token.withStopToken(sender, self.scope.stop.token()));
    }
    pub fn tryAssociate(self: @This()) Association {
        return self.scope.core.tryAssociate();
    }
};

pub fn getToken(self: *Self) Token {
    return .{ .scope = self };
}

pub fn close(self: *Self) void {
    self.core.close();
}

pub fn join(self: *Self) Join {
    return self.core.join();
}

pub fn requestStop(self: *Self) bool {
    self.core.beginDispatch();
    const requested = self.stop.requestStop();
    self.core.endDispatch(); // Last access; a join may destroy this scope.
    return requested;
}

pub fn deinit(self: *Self) void {
    self.stop.deinit();
    self.core.deinit();
}
