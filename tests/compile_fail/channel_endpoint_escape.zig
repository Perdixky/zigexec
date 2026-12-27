const ex = @import("zigexec");

test {
    const View = ex.sync.ChannelView(u32);
    _ = try ex.sync.channel(u32, .{ .capacity = 1 }).then(View.producer, .{}).syncWait(.{});
}
