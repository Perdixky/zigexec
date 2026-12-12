const std = @import("std");
const ex = @import("zigexec");

test {
    const Owned = ex.net.OwnedMessage(void);
    var ch = try ex.sync.Channel(Owned).init(std.testing.allocator, 1);
    const msg = try Owned.init(std.testing.allocator, .{ .payload = "hi" });
    _ = ch.send(msg);
}
