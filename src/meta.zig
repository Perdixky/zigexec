//! Generic compile-time type computations. Sender contracts live in protocol.
pub const containsPointer = @import("meta/structure.zig").containsPointer;

/// The outer error set of a completion or callback result. A tuple can
/// carry error unions as ordinary data without making the operation fail.
pub fn ErrorSet(comptime Result: type) type {
    return switch (@typeInfo(Result)) {
        .error_union => |info| info.error_set,
        .error_set => Result,
        else => error{},
    };
}

/// Query the actual result type at the delivery site, e.g. @TypeOf(result)
/// inside setValue. A generic receiver can see a different set on each call.
pub fn canError(comptime Result: type) bool {
    if (comptime @import("protocol/sender.zig").isSender(Result))
        @compileError("zigexec.meta.canError: pass @TypeOf(result) inside setValue instead of a sender type");
    const names = @typeInfo(ErrorSet(Result)).error_set.error_names orelse return true;
    return names.len != 0;
}

pub const Values = @import("meta/tuple.zig").Values;

/// Specialize a known function with argument TYPES, including generic factories.
/// Arguments must be runtime parameters; value-dependent comptime arguments need
/// explicit specialization in a wrapper. No function body is executed here.
pub fn ReturnOf(comptime function: anytype, comptime argument_types: anytype) type {
    return @TypeOf(@call(.auto, function, @as(Values(argument_types), undefined)));
}
