//! Callback resolution and explicit state construction. Plain/generic comptime
//! functions are automatically wrapped (zero-sized Fn for .{}, Bind for prefix
//! tuples). Struct callbacks follow positional or named initializer rules.
const diagnostics = @import("../detail/diagnostics.zig");
const tuple = @import("../detail/tuple.zig");
const Fn = @import("function.zig").Fn;
const bind_mod = @import("bind.zig");

pub fn isFunction(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"fn" => true,
        .pointer => |p| @typeInfo(p.child) == .@"fn",
        else => false,
    };
}

/// Normalize a callback struct type or comptime function together with its
/// explicit capture type list (e.g. `.{}` or `.{ T1, T2 }`). Used by
/// type-level constructors such as `Then`, `LetValue`, `Bulk`, `source.Pull`, and `sink.Push`.
pub fn Type(comptime callback: anytype, comptime arg_types: anytype) type {
    if (!tuple.isTuple(@TypeOf(arg_types)))
        @compileError("zigexec: expected a tuple of capture types such as .{} or .{T}");
    const arg_fields = @typeInfo(@TypeOf(arg_types)).@"struct".field_types;
    if (@TypeOf(callback) == type) {
        if (arg_fields.len != 0)
            @compileError("zigexec: capture types belong only to function callbacks; struct/sender types require .{}");
        return callback;
    }
    if (isFunction(@TypeOf(callback))) {
        if (arg_fields.len == 0) return Fn(callback);
        return bind_mod.Bind(callback, arg_types);
    }
    @compileError("zigexec: expected a function or a callback struct type declaring pub fn call(self, ...); got " ++ @typeName(@TypeOf(callback)));
}

/// Normalize a callback struct type or comptime function together with its
/// capture arguments. Empty `.{}` on a function yields `Fn(callback)` (matching
/// `Type(callback)`); a non-empty tuple yields `Bind(callback, ...)`.
pub fn Resolved(comptime callback: anytype, comptime Args: type) type {
    if (@TypeOf(callback) == type) return callback;
    if (isFunction(@TypeOf(callback))) {
        if (!tuple.isTuple(Args))
            @compileError("zigexec: function captures must be a tuple literal such as .{} or .{value}");
        const fields = @typeInfo(Args).@"struct".field_types;
        if (fields.len == 0) return Fn(callback);
        return bind_mod.Inferred(callback, Args);
    }
    @compileError("zigexec: expected a function or a callback struct type declaring pub fn call(self, ...); got " ++ @typeName(@TypeOf(callback)));
}

pub fn init(comptime callback: anytype, args: anytype) Resolved(callback, @TypeOf(args)) {
    const Callback = Resolved(callback, @TypeOf(args));
    if (comptime @TypeOf(callback) != type and isFunction(@TypeOf(callback))) {
        const fields = @typeInfo(@TypeOf(args)).@"struct".field_types;
        if (fields.len == 0) return .{};
        return bind_mod.bind(callback, args);
    }
    comptime diagnostics.requireCallback(Callback, "capture");
    return initState(Callback, args);
}

/// Initialize the fields shared by callback structs and custom pipe transforms.
pub fn initState(comptime Callback: type, args: anytype) Callback {
    const A = @TypeOf(args);
    if (A == Callback) return args;
    if (@typeInfo(A) != .@"struct") @compileError("callback state must be a tuple or named initializer");
    if (!@typeInfo(A).@"struct".is_tuple or @typeInfo(A).@"struct".field_names.len == 0) {
        const fields = @typeInfo(Callback).@"struct";
        inline for (@typeInfo(A).@"struct".field_names) |name| {
            if (!@hasField(Callback, name)) @compileError("zigexec.capture: " ++ @typeName(Callback) ++ " has no field " ++ name);
        }
        var result: Callback = undefined;
        inline for (fields.field_names, fields.field_types, fields.field_attrs) |name, T, attrs| {
            if (@hasField(A, name)) {
                comptime diagnostics.checkType(T, @TypeOf(@field(args, name)), "zigexec.capture: " ++ @typeName(Callback) ++ "." ++ name);
                @field(result, name) = @field(args, name);
            } else if (attrs.defaultValue(T)) |value| {
                @field(result, name) = value;
            } else @compileError("zigexec.capture: " ++ @typeName(Callback) ++ " missing field " ++ name);
        }
        return result;
    }
    const fields = @typeInfo(Callback).@"struct";
    if (fields.field_names.len != args.len)
        @compileError("zigexec.capture: " ++ @typeName(Callback) ++ " positional state must supply every field; use a named initializer for defaults");
    var result: Callback = undefined;
    inline for (fields.field_names, fields.field_types, 0..) |name, T, i| {
        comptime diagnostics.checkType(T, @TypeOf(args[i]), "zigexec.capture: " ++ @typeName(Callback) ++ "." ++ name);
        @field(result, name) = args[i];
    }
    return result;
}
