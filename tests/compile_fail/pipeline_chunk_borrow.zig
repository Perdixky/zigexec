const ex = @import("zigexec");

const Item = struct { value: ?(error{ReadFailed}![]const u8) };

test {
    _ = ex.sender(ex.source.fromSlice(Item, &.{}), ex.pipe.chunk(4), ex.sink.discard());
}
