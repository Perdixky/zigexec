const ex = @import("zigexec");

test "passing push port as source is rejected at compile time" {
    _ = ex.sender(ex.sink.discard(), ex.pipe.identity(), ex.sink.discard());
}
