const ex = @import("zigexec");

const Framer = struct {
    pub const transport: ex.net.framing.Transport = .reliable_stream;
    pub const encodeMessage = true;
};

test {
    _ = ex.net.protocol.Outgoing(Framer);
}
