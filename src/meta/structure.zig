//! Structural type predicates. Pointer traversal stops at the pointer.
pub fn matchesAny(comptime T: type, comptime predicate: fn (type) bool) bool {
    if (predicate(T)) return true;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_types) |Field| if (matchesAny(Field, predicate)) return true;
        },
        .@"union" => |info| {
            inline for (info.field_types) |Field| if (matchesAny(Field, predicate)) return true;
        },
        .optional => |info| return matchesAny(info.child, predicate),
        .array => |info| return matchesAny(info.child, predicate),
        .error_union => |info| return matchesAny(info.payload, predicate),
        .vector => |info| return matchesAny(info.child, predicate),
        else => {},
    }
    return false;
}

fn isPointerType(comptime T: type) bool {
    return @typeInfo(T) == .pointer;
}

/// True when T directly or recursively contains any pointer or slice.
pub fn containsPointer(comptime T: type) bool {
    return matchesAny(T, isPointerType);
}
