const ex = @import("zigexec");

const BorrowedStruct = struct {
    pub const borrowed_result = true;
    id: u64,
};

test {
    const items = [_]BorrowedStruct{.{ .id = 1 }};
    _ = ex.pipeline(ex.source.fromSlice(BorrowedStruct, &items), ex.pipe.chunk(2), ex.sink.discard());
}
