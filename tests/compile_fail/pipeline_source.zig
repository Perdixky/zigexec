const ex = @import("zigexec");
test {
    _ = ex.sender(ex.just(.{}), ex.pipe.identity(), ex.sink.discard());
}
