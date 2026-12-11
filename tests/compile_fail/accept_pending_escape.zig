const ex = @import("zigexec");

test "syncWait rejects borrowed PendingTicket from acceptPending" {
    const pc = ex.net.preconnection(.{ .security = .plaintext }, ex.net.framing.byteStream(.{}));
    const Listener = @TypeOf(pc).ListenerView(*ex.IoUring);
    const l: Listener = undefined;
    _ = l.acceptPending().syncWait(.{}) catch {};
}
