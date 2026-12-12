const ex = @import("zigexec");

test {
    var queue: ex.sync.Channel(ex.net.BufferLease) = undefined;
    _ = queue.send(.{});
}
