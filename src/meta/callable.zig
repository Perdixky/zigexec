//! Function types and conservative checks for Zig argument coercions.
const std = @import("std");

pub fn isFunction(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"fn" => true,
        .pointer => |p| @typeInfo(p.child) == .@"fn",
        else => false,
    };
}

pub fn Stored(comptime T: type) type {
    return if (@typeInfo(T) == .@"fn") *const T else T;
}

pub fn Payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}

pub fn checkType(comptime Expected: type, comptime Actual: type, comptime context: []const u8) void {
    if (definitelyIncompatible(Expected, Actual))
        @compileError(context ++ ": expected " ++ @typeName(Expected) ++ ", got " ++ @typeName(Actual));
}

// Reject provable mismatches, while leaving legal Zig coercions available.
fn definitelyIncompatible(comptime E: type, comptime A: type) bool {
    if (E == A or A == noreturn or @typeInfo(A) == .undefined) return false;
    const e = @typeInfo(E);
    const a = @typeInfo(A);
    if (e == .optional) return if (a == .null) false else definitelyIncompatible(e.optional.child, if (a == .optional) a.optional.child else A);
    if (e == .error_union) return if (a == .error_set) false else definitelyIncompatible(e.error_union.payload, if (a == .error_union) a.error_union.payload else A);
    return switch (e) {
        .int => |to| switch (a) {
            .comptime_int => false,
            .int => |from| if (to.signedness == from.signedness) to.bits < from.bits else to.signedness == .unsigned or to.bits <= from.bits,
            else => true,
        },
        .float => |to| switch (a) {
            .comptime_int, .comptime_float => false,
            .float => |from| to.bits < from.bits,
            else => true,
        },
        .bool => a != .bool,
        .pointer => a != .pointer,
        .@"enum" => a != .enum_literal,
        .void => a != .void,
        else => false,
    };
}
