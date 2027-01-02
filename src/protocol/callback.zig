//! Callable structs, bound function signatures and capture initialization.
const std = @import("std");
const isSender = @import("sender.zig").isSender;
const functions = @import("../meta/callable.zig");
const workarounds = @import("../detail/workarounds.zig");
const tuple = @import("../meta/tuple.zig");
const Fn = @import("../callbacks/function.zig").Fn;
const bind_mod = @import("../callbacks/bind.zig");
const checkType = functions.checkType;
const isFunction = functions.isFunction;
const Stored = functions.Stored;
const Payload = functions.Payload;

/// Function adapters bind a prefix of arguments before the upstream tuple.
/// Match the adapter type itself, so a similarly named declaration on a
/// user callback cannot bypass the checks for call(self, ...).
pub fn isFunctionAdapter(comptime F: type) bool {
    if (@typeInfo(F) != .@"struct" or !@hasDecl(F, "__zigexec_function")) return false;
    const function = F.__zigexec_function;
    if (!isFunction(@TypeOf(function))) return false;
    return F == Fn(function) or
        (@hasField(F, "prefix") and F == bind_mod.Bound(function, @FieldType(F, "prefix")));
}

pub fn requireCallback(comptime F: type, comptime stage: []const u8) void {
    if (@typeInfo(F) != .@"struct")
        @compileError("zigexec." ++ stage ++ ": expected a function or a callback struct type declaring pub fn call(self, ...); got " ++ @typeName(F));
    if (isFunctionAdapter(F)) return;
    if (!@hasDecl(F, "call") or @typeInfo(@TypeOf(@field(F, "call"))) != .@"fn")
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(F) ++ " must declare pub fn call(self, ...)");
    const params = @typeInfo(@TypeOf(@field(F, "call"))).@"fn".param_types;
    if (params.len == 0)
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(F) ++ ".call must take self (Callback, *Callback, or *const Callback) as its first parameter");
    const Self = params[0] orelse F;
    if (Self != F and Self != *F and Self != *const F)
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(F) ++ ".call first parameter (self) must be Callback, *Callback, or *const Callback; got " ++ @typeName(Self));
}

pub fn checkCall(comptime F: type, comptime Args: type, comptime stage: []const u8) void {
    requireCallback(F, stage);
    if (isFunctionAdapter(F)) {
        const Prefix = if (@hasField(F, "prefix")) @FieldType(F, "prefix") else @Tuple(&.{});
        const prefix_types = @typeInfo(Prefix).@"struct".field_types;
        checkFunctionParameters(@TypeOf(F.__zigexec_function), prefix_types, Args, @typeName(F), stage);
    } else {
        checkParameters(@TypeOf(F.call), Args, 1, @typeName(F) ++ ".call", stage);
    }
}

fn checkFunctionParameters(
    comptime Function: type,
    comptime prefix_types: []const type,
    comptime Args: type,
    comptime name: []const u8,
    comptime stage: []const u8,
) void {
    const FT = if (@typeInfo(Function) == .pointer) @typeInfo(Function).pointer.child else Function;
    const expected = @typeInfo(FT).@"fn".param_types;
    if (expected.len < prefix_types.len)
        @compileError(std.fmt.comptimePrint("zigexec.{s}: {s} expects {d} total argument(s), but {d} captured argument(s) were bound", .{ stage, name, expected.len, prefix_types.len }));
    for (expected[0..prefix_types.len], prefix_types, 0..) |maybe_T, A, i| {
        if (maybe_T) |T| checkType(T, A, std.fmt.comptimePrint("zigexec.{s}: {s} captured argument {d}", .{ stage, name, i }));
    }
    checkParameters(Function, Args, prefix_types.len, name, stage);
}

fn checkParameters(comptime Function: type, comptime Args: type, comptime skip: usize, comptime name: []const u8, comptime stage: []const u8) void {
    const FT = if (@typeInfo(Function) == .pointer) @typeInfo(Function).pointer.child else Function;
    const info = @typeInfo(FT).@"fn";
    const actual = @typeInfo(Args).@"struct".field_types;
    const expected = info.param_types[skip..];
    if (actual.len != expected.len)
        @compileError(std.fmt.comptimePrint("zigexec.{s}: {s} expects {d} upstream value(s), but upstream provides {d}", .{ stage, name, expected.len, actual.len }));
    for (expected, actual, 0..) |maybe_T, A, i| {
        if (maybe_T) |T| checkType(T, A, std.fmt.comptimePrint("zigexec.{s}: {s} upstream argument {d}", .{ stage, name, i }));
    }
}

pub fn CheckedResult(comptime F: type, comptime Args: type, comptime stage: []const u8) type {
    checkCall(F, Args, stage);
    return InvokeResult(F, Args);
}

/// Specialize using upstream argument types, rather than an unspecialized
/// function's return_type (which is null for many useful generic callbacks).
pub fn InvokeResult(comptime F: type, comptime Args: type) type {
    if (@typeInfo(F) == .@"struct") {
        if (isFunctionAdapter(F))
            return @TypeOf(@call(.auto, F.callTuple, .{ @as(F, undefined), @as(Args, undefined) }));
        if (!@hasDecl(F, "call")) @compileError("zigexec: " ++ @typeName(F) ++ " must declare pub fn call(self, ...)");
        const SelfArgs = @Tuple(&.{SelfArgument(F, "call")});
        const CallArgs = workarounds.TupleConcatTypeWorkaround(SelfArgs, Args);
        return @TypeOf(@call(.auto, F.call, @as(CallArgs, undefined)));
    }
    const Function = switch (@typeInfo(F)) {
        .pointer => |p| p.child,
        .@"fn" => F,
        else => @compileError("zigexec: expected a function or a callback struct type declaring pub fn call(self, ...); got " ++ @typeName(F)),
    };
    if (@typeInfo(Function) != .@"fn") @compileError("callback pointer must point to a function");
    if (@typeInfo(Function).@"fn".is_generic)
        @compileError("generic functions require their comptime value (pass the function directly rather than @TypeOf(fn))");
    return @typeInfo(Function).@"fn".return_type orelse
        @compileError("callback return type requires specialization; pass the function directly rather than @TypeOf(fn)");
}

/// Dispatch against operation-owned storage, so a factory with pointer self
/// may safely lend captured buffers to its child sender.
pub fn SelfArgument(comptime F: type, comptime method: []const u8) type {
    const params = @typeInfo(@TypeOf(@field(F, method))).@"fn".param_types;
    if (params.len == 0) @compileError("call needs a self parameter");
    const First = params[0] orelse F;
    if (First != F and First != *F and First != *const F)
        @compileError("call self must be Callback, *Callback, or *const Callback");
    return First;
}

pub fn ReturnedValues(comptime T: type) type {
    return if (Payload(T) == void) @Tuple(&.{}) else @Tuple(&.{Payload(T)});
}

/// Normalize a callback struct type or comptime function together with its
/// explicit capture type list (e.g. `.{}` or `.{ T1, T2 }`). Used by
/// type-level constructors such as `Then`, `LetValue`, and `Bulk`.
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

/// Infer an ordinary/callable-struct callback or function using a tuple of argument types.
pub fn CallResult(comptime Callback: anytype, comptime Args: type) type {
    const F = Type(Callback, .{});
    return InvokeResult(Stored(F), Args);
}

fn hasCall(comptime F: type) bool {
    if (@typeInfo(F) != .@"struct") return false;
    return (@hasDecl(F, "call") and @typeInfo(@TypeOf(F.call)) == .@"fn") or
        isFunctionAdapter(F);
}

/// Validate captures before materializing a stateful callback. Positional
/// tuples initialize every field. Named initializers may use defaults.
pub fn requireState(comptime Callback: type, comptime A: type) void {
    if (@typeInfo(A) != .@"struct") @compileError("callback state must be a tuple or named initializer");
    const args = @typeInfo(A).@"struct";
    const fields = @typeInfo(Callback).@"struct";
    const prefix = "zigexec.capture: " ++ @typeName(Callback);
    if (args.is_tuple and args.field_names.len != 0) {
        if (fields.field_names.len != args.field_names.len)
            @compileError(prefix ++ " positional state must supply every field; use a named initializer for defaults");
        for (fields.field_names, fields.field_types, args.field_types) |name, T, Actual|
            checkType(T, Actual, prefix ++ "." ++ name);
        return;
    }
    for (args.field_names) |name| {
        if (!@hasField(Callback, name)) @compileError(prefix ++ " has no field " ++ name);
    }
    for (fields.field_names, fields.field_types, fields.field_attrs) |name, T, attrs| {
        if (@hasField(A, name)) {
            checkType(T, @FieldType(A, name), prefix ++ "." ++ name);
        } else if (attrs.default_value_ptr == null) @compileError(prefix ++ " missing field " ++ name);
    }
}

pub const Operand = enum { factory, body };
pub fn operand(comptime T: type) Operand {
    if (isSender(T)) return .body;
    if (hasCall(T)) return .factory;
    @compileError("zigexec.letValue: expected a function, a factory struct type declaring pub fn call(self, ...), or a sender value (Values, Operation(R), connectInto); got " ++ @typeName(T));
}

pub fn requireFactory(comptime F: type, comptime stage: []const u8) void {
    if (isSender(F))
        @compileError("zigexec." ++ stage ++ ": pass a constructed sender value; only a factory callback is passed as a type");
    requireCallback(F, stage);
}

pub fn requireBody(comptime T: type, comptime A: type, comptime stage: []const u8) void {
    if (operand(T) == .factory)
        @compileError("zigexec." ++ stage ++ ": pass the factory type as the first argument and its captures as the second");
    if (@typeInfo(A) != .@"struct" or @typeInfo(A).@"struct".field_names.len != 0)
        @compileError("zigexec." ++ stage ++ ": sender operands require .{} args; captures belong to factory callbacks");
}
