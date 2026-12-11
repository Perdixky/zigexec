const ex = @import("zigexec");
const Sink = struct {
    pub fn push(_: *const @This(), item: u8) ex.Just(.{u8}) {
        return ex.just(item);
    }
    pub fn finish(_: *const @This()) ex.Just(.{}) {
        return ex.just(.{});
    }
};
test {
    _ = ex.sender(ex.source.fromSlice(u8, "x"), ex.pipe.identity(), Sink{});
}
