//! Uniform continuation dispatch. Factory identity is a comptime type or
//! function; sender and expression operands retain their runtime captures
//! without type erasure.
const Let = @import("let.zig").Let;
const scope = @import("let_scope.zig");
const cb = @import("../callbacks/init.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const isSender = diagnostics.isSender;

pub const Kind = enum { factory, body };
pub fn kind(comptime T: type) Kind {
    if (scope.isExpression(T) or isSender(T)) return .body;
    if (@typeInfo(T) == .@"struct") {
        if (@hasDecl(T, "call") or @hasDecl(T, "__zigexec_call_tuple")) return .factory;
    }
    @compileError("zigexec.letValue: expected a function, a factory struct type declaring pub fn call(self, ...), a sender value (Values, Operation(R), connectInto), or an upstream() subchain; got " ++ @typeName(T));
}

pub fn LetValue(comptime S: type, comptime Target: anytype, comptime arg_types: anytype) type {
    const T = cb.Type(Target, arg_types);
    return switch (kind(T)) {
        .factory => Let(S, T, .value),
        .body => scope.Scope(S, T),
    };
}

/// A type or function operand is implicitly comptime in Zig, while a
/// sender/expression operand can carry runtime state. args initializes only
/// factory callbacks (or binds leading parameters on a function).
/// Single canonical target normalization rule shared by `capture`, `letValue`,
/// `Sender.letValue`, and `Expression.letValue`.
pub fn capture(
    target: anytype,
    args: anytype,
) if (@TypeOf(target) == type) target else if (@typeInfo(@TypeOf(target)) == .@"fn") cb.Resolved(target, @TypeOf(args)) else @TypeOf(target) {
    if (@TypeOf(target) == type) {
        if (comptime scope.isExpression(target) or isSender(target))
            @compileError("zigexec.letValue: pass a constructed sender/subchain value; only a factory callback is passed as a type");
        comptime diagnostics.requireCallback(target, "letValue");
        return cb.init(target, args);
    }
    if (comptime @typeInfo(@TypeOf(target)) == .@"fn") {
        return cb.init(target, args);
    }
    if (comptime kind(@TypeOf(target)) == .factory)
        @compileError("zigexec.letValue: pass the factory type as the first argument and its captures as the second");
    const A = @TypeOf(args);
    if (@typeInfo(A) != .@"struct" or @typeInfo(A).@"struct".field_names.len != 0)
        @compileError("zigexec.letValue: sender/subchain operands require .{} as args; captures belong to factory callbacks");
    return target;
}

pub fn letValue(
    sender: anytype,
    target: anytype,
    args: anytype,
) LetValue(@TypeOf(sender), @TypeOf(capture(target, args)), .{}) {
    const state = capture(target, args);
    return switch (comptime kind(@TypeOf(state))) {
        .factory => .{ .sender = sender, .callback = state },
        .body => .{ .sender = sender, .body = state },
    };
}
