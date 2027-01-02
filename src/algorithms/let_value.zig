//! Uniform continuation dispatch. Factory identity is a comptime type or
//! function. Sender operands are already constructed and ignore predecessor
//! values, while callbacks receive captured arguments followed by predecessor
//! values.
const Let = @import("let.zig").Let;
const scope = @import("let_scope.zig");
const cb = @import("../callbacks/init.zig");
const contract = @import("../protocol/callback.zig");

pub fn LetValue(comptime S: type, comptime Target: anytype, comptime arg_types: anytype) type {
    const T = cb.Type(Target, arg_types);
    return switch (contract.operand(T)) {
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
        comptime contract.requireFactory(target, stage);
        return cb.init(target, args);
    }
    if (comptime @typeInfo(@TypeOf(target)) == .@"fn") return cb.init(target, args);
    comptime contract.requireBody(@TypeOf(target), @TypeOf(args), stage);
    return target;
}

pub fn letValue(
    sender: anytype,
    target: anytype,
    args: anytype,
) LetValue(@TypeOf(sender), @TypeOf(capture(target, args)), .{}) {
    const state = capture(target, args);
    return switch (comptime contract.operand(@TypeOf(state))) {
        .factory => .{ .sender = sender, .callback = state },
        .body => .{ .sender = sender, .body = state },
    };
}
