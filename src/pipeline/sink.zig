const ex = @import("../root.zig");
const port = @import("port.zig");

pub const push = port.push;
pub const Push = port.Push;

pub fn discard() Discard {
    return .{};
}
pub const Discard = struct {
    pub const port_direction: port.Direction = .push;
    pub fn push(_: *const @This(), _: anytype) ex.Just(.{}) {
        return ex.just(.{});
    }
    pub fn finish(_: *const @This()) ex.Just(.{}) {
        return ex.just(.{});
    }
};

pub fn count() Count {
    return .{};
}
pub const Count = struct {
    pub const port_direction: port.Direction = .push;
    total: usize = 0,
    pub fn push(self: *@This(), _: anytype) ex.Just(.{}) {
        self.total += 1;
        return ex.just(.{});
    }
    pub fn finish(self: *const @This()) ex.Just(.{usize}) {
        return ex.just(.{self.total});
    }
};
