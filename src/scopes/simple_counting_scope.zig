//! Association counting only: no allocation, scheduler ownership, or error policy.
const Core = @import("core.zig").Core(false);
const Self = @This();

pub const State = Core.State;
pub const max_associations = Core.max_associations;
pub const Association = Core.Association;
pub const Join = Core.Join;

core: Core = .{},

pub fn deinit(self: *Self) void {
    self.core.deinit();
}

pub const Token = struct {
    scope: *Self,
    pub fn Wrap(comptime S: type) type {
        return S;
    }
    pub fn wrap(_: @This(), sender: anytype) Wrap(@TypeOf(sender)) {
        return sender;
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
