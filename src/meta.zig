//! Public compile-time queries. These analyze types; they never execute work.
const c = @import("detail/callable.zig");
const diagnostics = @import("detail/diagnostics.zig");
const value_traits = @import("execution/value_traits.zig");

const behaviour = @import("detail/completion_behaviour.zig");
pub const Timing = behaviour.Timing;
pub const Affinity = behaviour.Affinity;
pub const Topology = behaviour.Topology;
pub const CompletionBehaviour = behaviour.CompletionBehaviour;
pub const getCompletionBehaviour = behaviour.getCompletionBehaviour;
pub const deinitKind = @import("execution/cleanup.zig").deinitKind;
pub const isSender = diagnostics.isSender;
pub const isScopeAssociation = diagnostics.isScopeAssociation;
pub const isScopeToken = diagnostics.isScopeToken;
pub const containsPointer = value_traits.containsPointer;
pub const borrowsOperation = value_traits.borrowsOperation;
pub const isIndependent = value_traits.isIndependent;
pub const isTransferable = value_traits.isTransferable;
pub const isChannelOwned = value_traits.isChannelOwned;
pub const isOwnedValue = value_traits.isOwnedValue;
pub const containsOwned = value_traits.containsOwned;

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
    if (comptime isSender(Result))
        @compileError("zigexec.meta.canError: pass @TypeOf(result) inside setValue instead of a sender type");
    const names = @typeInfo(ErrorSet(Result)).error_set.error_names orelse return true;
    return names.len != 0;
}

/// True when `S` genuinely supports `.clone()` (checking the underlying
/// implementation rather than the fluent facade's forwarding method).
pub fn isCloneable(comptime S: type) bool {
    const Impl = if (@typeInfo(S) == .@"struct" and @hasDecl(S, "__zigexec_facade")) S.Implementation else S;
    if (@typeInfo(Impl) != .@"struct") return false;
    if (@hasDecl(Impl, "can_clone")) return Impl.can_clone;
    return @hasDecl(Impl, "clone");
}

/// Build a success/argument tuple from a list of types: Values(.{i64, bool}).
pub fn Values(comptime types: anytype) type {
    var fields: [types.len]type = undefined;
    for (types, 0..) |T, i| {
        if (@TypeOf(T) != type) @compileError("Values expects a list of types, e.g. .{ i64, bool }");
        fields[i] = T;
    }
    return @Tuple(&fields);
}

pub fn ValuesOf(comptime S: type) type {
    return S.Values;
}

/// The sole successful value; use ValuesOf for zero or multiple values.
pub fn ValueOf(comptime S: type) type {
    const fields = @typeInfo(S.Values).@"struct".field_types;
    if (fields.len != 1) @compileError("ValueOf requires exactly one value; use ValuesOf for the complete tuple");
    return fields[0];
}

pub fn OperationOf(comptime S: type, comptime R: type) type {
    return @import("execution/receiver.zig").OperationOf(S, R);
}

pub fn WaitResult(comptime S: type) type {
    return anyerror!?S.Values;
}

/// Specialize a known function with argument TYPES, including generic factories.
/// Arguments must be runtime parameters; value-dependent comptime arguments need
/// explicit specialization in a wrapper. No function body is executed here.
pub fn ReturnOf(comptime function: anytype, comptime argument_types: anytype) type {
    return @TypeOf(@call(.auto, function, @as(Values(argument_types), undefined)));
}

/// Infer an ordinary/callable-struct callback or function using a tuple of argument types.
pub fn CallResult(comptime Callback: anytype, comptime Args: type) type {
    const F = @import("callbacks/init.zig").Type(Callback, .{});
    return c.InvokeResult(c.Stored(F), Args);
}
