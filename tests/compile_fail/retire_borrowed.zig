const ex = @import("zigexec");

test "retire rejects borrowed views" {
    const pc = ex.net.preconnection(.{ .security = .plaintext }, ex.net.framing.byteStream(.{}));
    _ = pc.listen(@as(*ex.IoUring, undefined), .{}).retire();
}
