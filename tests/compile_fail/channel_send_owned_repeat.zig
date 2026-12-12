const std = @import("std");
const ex = @import("zigexec");

test {
    const Owned = ex.net.OwnedMessage(void);
    var ch = try ex.sync.Channel(Owned).init(std.testing.allocator, 1);
    var msg = try Owned.init(std.testing.allocator, .{ .payload = "hi" });
    _ = ex.repeat(ch.sendOwned(&msg));
}
