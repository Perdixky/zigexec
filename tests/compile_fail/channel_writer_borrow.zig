const ex = @import("zigexec");

test {
    var queue: ex.sync.Channel([]const u8) = undefined;
    _ = queue.writer();
}
