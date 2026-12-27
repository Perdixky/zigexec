const ex = @import("zigexec");

const Framer = struct {
    pub const transport: ex.net.framing.Transport = .reliable_stream;
    pub const Metadata = struct { value: ?(error{ReadFailed}![]const u8) };
    pub const Decoder = struct {};
};

test {
    _ = ex.net.OwnedMessage(Framer.Metadata);
}
