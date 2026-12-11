const ex = @import("zigexec");

test "syncWait rejects borrowed listener views" {
    const pc = ex.net.preconnection(.{ .security = .plaintext }, ex.net.framing.byteStream(.{}));
    _ = pc.listen(@as(*ex.IoUring, undefined), .{}).syncWait(.{}) catch {};
}
