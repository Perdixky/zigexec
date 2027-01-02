//! Callback resolution and explicit state construction. Plain/generic comptime
//! functions are automatically wrapped (zero-sized Fn for .{}, Bind for prefix
//! tuples). Struct callbacks follow positional or named initializer rules.
const contract = @import("../protocol/callback.zig");
const bind_mod = @import("bind.zig");
const isFunction = @import("../meta/callable.zig").isFunction;
pub const Type = contract.Type;
pub const Resolved = contract.Resolved;

pub fn init(comptime callback: anytype, args: anytype) Resolved(callback, @TypeOf(args)) {
    const Callback = Resolved(callback, @TypeOf(args));
    if (comptime @TypeOf(callback) != type and isFunction(@TypeOf(callback))) {
        const fields = @typeInfo(@TypeOf(args)).@"struct".field_types;
        if (fields.len == 0) return .{};
        return bind_mod.bind(callback, args);
    }
    comptime contract.requireCallback(Callback, "capture");
    return initState(Callback, args);
}

/// Initialize the fields of a callback struct.
pub fn initState(comptime Callback: type, args: anytype) Callback {
    const A = @TypeOf(args);
    if (A == Callback) return args;
    comptime contract.requireState(Callback, A);
    const positional = @typeInfo(A).@"struct".is_tuple and @typeInfo(A).@"struct".field_names.len != 0;
    const fields = @typeInfo(Callback).@"struct";
    var result: Callback = undefined;
    inline for (fields.field_names, fields.field_types, fields.field_attrs, 0..) |name, T, attrs, i| {
        @field(result, name) = if (positional) args[i] else if (@hasField(A, name)) @field(args, name) else attrs.defaultValue(T).?;
    }
    return result;
}
