const ex = @import("zigexec");

test {
    var queue: ex.sync.Channel(struct { lease: ?ex.net.BufferLease }) = undefined;
    _ = queue.send(.{ .lease = .{} });
}
