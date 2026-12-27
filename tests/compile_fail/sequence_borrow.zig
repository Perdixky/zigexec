const ex = @import("zigexec");

test {
    var sem = try ex.sync.Semaphore.init(1, 1);
    _ = try ex.sequence(.{ sem.acquirePermit(), ex.just(42) }).syncWait(.{});
}
