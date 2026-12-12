const ex = @import("zigexec");
const std = @import("std");

test {
    var queue: ex.sync.Channel(ex.net.OwnedMessage(void)) = undefined;
    _ = try queue.receive().split(std.testing.allocator);
}
