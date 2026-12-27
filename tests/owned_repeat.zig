const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;

fn done(counter: *usize) bool {
    counter.* += 1;
    return counter.* == 3;
}

test "repeat keeps an association engaged until final cleanup" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    var count: usize = 0;
    const body = ex.just(.{}).then(done, .{&count});
    var associated = ex.associate(body, scope.getToken());
    defer associated.deinit();
    try t.expect((try associated.move().repeatUntil().syncWait(.{})) != null);
    try t.expectEqual(3, count);
    try t.expectEqual(0, scope.core.count);
    _ = try scope.join().syncWait(.{});
}

test "an owned send stops after one transfer including through a scheduler hop" {
    const Owned = ex.net.OwnedMessage(void);
    inline for (.{ false, true }) |asynchronous| {
        var channel = try ex.sync.Channel(Owned).init(t.allocator, 2);
        defer channel.deinit();
        var item = try Owned.init(t.allocator, .{ .payload = "hi" });
        defer item.deinit();
        const send = if (asynchronous) channel.asyncPush(&item) else channel.sendOwned(&item);
        try t.expectEqual(null, try send.repeat().syncWait(.{}));
        try t.expect(!item.isOwned());
        var received = try channel.tryPop();
        defer received.deinit();
        try t.expectEqualStrings("hi", received.frame.payload);
        try t.expectError(error.ChannelEmpty, channel.tryPop());
    }
}

test "repeated sequence checks only the selected variant and never copies a permit" {
    const Choice = union(enum) { empty: ex.Just(.{}), held: ex.sync.Semaphore.Permit.Hold };
    const selected = ex.variantSender(Choice{ .empty = ex.just(.{}) });
    var count: usize = 0;
    const task = ex.sequence(.{ selected, ex.just(.{}).then(done, .{&count}) });
    try t.expect((try task.repeatUntil().syncWait(.{})) != null);
    try t.expectEqual(3, count);

    var sem = try ex.sync.Semaphore.init(1, 1);
    const permit = (try sem.acquireOwnedPermit().syncWait(.{})).?[0];
    const held = ex.variantSender(Choice{ .held = permit.hold() });
    try t.expectEqual(null, try ex.sequence(.{ held, ex.just(.{}) }).repeat().syncWait(.{}));
    try t.expectEqual(1, sem.available);
}

test "retiring an association does not resurrect it on reset" {
    var scope: ex.SimpleCountingScope = .{};
    defer scope.deinit();
    const task = ex.associate(ex.just(.{}), scope.getToken()).retire();
    try t.expectEqual(null, try task.repeat().syncWait(.{}));
    try t.expectEqual(0, scope.core.count);
    _ = try scope.join().syncWait(.{});
}
