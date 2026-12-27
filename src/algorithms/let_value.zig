//! Uniform continuation dispatch. Factory identity is a comptime type or
//! function. Sender operands are already constructed and ignore predecessor
//! values, while callbacks receive captured arguments followed by predecessor
//! values.
const Let = @import("let.zig").Let;
const scope = @import("let_scope.zig");
const cb = @import("../callbacks/init.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const isSender = diagnostics.isSender;

pub const Kind = enum { factory, body };
pub fn kind(comptime T: type) Kind {
    if (isSender(T)) return .body;
    if (@typeInfo(T) == .@"struct") {
        if (@hasDecl(T, "call") or @hasDecl(T, "__zigexec_call_tuple")) return .factory;
    }
    @compileError("zigexec.letValue: expected a function, a factory struct type declaring pub fn call(self, ...), or a sender value (Values, Operation(R), connectInto); got " ++ @typeName(T));
}

pub fn LetValue(comptime S: type, comptime Target: anytype, comptime arg_types: anytype) type {
    const T = cb.Type(Target, arg_types);
    return switch (kind(T)) {
        .factory => Let(S, T, .value),
        .body => scope.Scope(S, T),
    };
}

/// A function or callback type is implicitly comptime in Zig. Its captures
/// initialize the callback, while sender values must be passed with `.{}`.
pub fn capture(
    target: anytype,
    args: anytype,
) if (@TypeOf(target) == type) target else if (@typeInfo(@TypeOf(target)) == .@"fn") cb.Resolved(target, @TypeOf(args)) else @TypeOf(target) {
    return captureFor("letValue", target, args);
}

pub fn captureFor(
    comptime stage: []const u8,
    target: anytype,
    args: anytype,
) if (@TypeOf(target) == type) target else if (@typeInfo(@TypeOf(target)) == .@"fn") cb.Resolved(target, @TypeOf(args)) else @TypeOf(target) {
    if (@TypeOf(target) == type) {
        if (comptime isSender(target))
            @compileError("zigexec." ++ stage ++ ": pass a constructed sender value; only a factory callback is passed as a type");
        comptime diagnostics.requireCallback(target, stage);
        return cb.init(target, args);
    }
    if (comptime @typeInfo(@TypeOf(target)) == .@"fn") {
        return cb.init(target, args);
    }
    if (comptime kind(@TypeOf(target)) == .factory)
        @compileError("zigexec." ++ stage ++ ": pass the factory type as the first argument and its captures as the second");
    const A = @TypeOf(args);
    if (@typeInfo(A) != .@"struct" or @typeInfo(A).@"struct".field_names.len != 0)
        @compileError("zigexec." ++ stage ++ ": sender operands require .{} args; captures belong to factory callbacks");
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
