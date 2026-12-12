const ex = @import("zigexec");

const BorrowedUnion = union(enum) {
    pub const borrowed_result = true;
    id: u64,
};

test {
    _ = try ex.just(@as(BorrowedUnion, .{ .id = 1 })).syncWait(.{});
}
