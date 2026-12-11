const ex = @import("zigexec");
test {
    _ = ex.sender(ex.source.fromSlice(u8, "x"), struct {}{}, ex.sink.discard());
}
