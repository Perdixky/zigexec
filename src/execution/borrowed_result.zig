//! Detect completion values that borrow operation storage and must be consumed
//! before operation cleanup completes.
pub fn contains(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (@hasDecl(T, "borrowed_result")) return true;
            inline for (info.field_types) |Field| if (contains(Field)) return true;
        },
        .@"union" => |info| {
            inline for (info.field_types) |Field| if (contains(Field)) return true;
        },
        .optional => |info| return contains(info.child),
        .array => |info| return contains(info.child),
        .error_union => |info| return contains(info.payload),
        else => {},
    }
    return false;
}
