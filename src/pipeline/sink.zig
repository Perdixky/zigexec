const fluent = @import("../execution/sender.zig");
const types = @import("../types.zig");
const immediate = @import("../senders/immediate.zig");
const port = @import("port.zig");

pub const push = port.push;
pub const Push = port.Push;

pub fn discard() Discard {
    return .{};
}
pub const Discard = struct {
    pub const port_direction: port.Direction = .push;
    pub fn push(_: *const @This(), _: anytype) types.Just(.{}) {
        return fluent.asSender(immediate.just(.{}));
    }
    pub fn finish(_: *const @This()) types.Just(.{}) {
        return fluent.asSender(immediate.just(.{}));
    }
};

pub fn count() Count {
    return .{};
}
pub const Count = struct {
    pub const port_direction: port.Direction = .push;
    total: usize = 0,
    pub fn push(self: *@This(), _: anytype) types.Just(.{}) {
        self.total += 1;
        return fluent.asSender(immediate.just(.{}));
    }
    pub fn finish(self: *const @This()) types.Just(.{usize}) {
        return fluent.asSender(immediate.just(.{self.total}));
    }
};
