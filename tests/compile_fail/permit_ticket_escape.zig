const ex = @import("zigexec");

test "PermitTicket cannot escape acquirePermit cleanup via syncWait" {
    var permits = try ex.sync.Semaphore.init(1, 1);
    _ = try permits.acquirePermit().syncWait(.{});
}
