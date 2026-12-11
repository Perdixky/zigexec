const ex = @import("zigexec");

const Framer = struct {
    pub const transport: ex.net.framing.Transport = .reliable_stream;
    pub const Metadata = struct { value: ?(error{ReadFailed}![]const u8) };
    pub const Decoder = struct {};
};

test {
    const pc = ex.net.preconnection(.{}, Framer{});
    var owner: @TypeOf(pc).Connection(*ex.IoUring) = .{};
    _ = ex.sender(owner.view().messagesOwned(.{}), ex.pipe.identity(), ex.sink.discard());
}
