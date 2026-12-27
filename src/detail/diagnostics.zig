//! Early, contextual diagnostics for mistakes visible from reflected signatures.
//! This is deliberately not a replacement for Zig's full coercion checker.
//! Value-dependent and complex structural coercions remain compiler-checked.
const std = @import("std");

pub fn requireCallback(comptime F: type, comptime stage: []const u8) void {
    if (@typeInfo(F) != .@"struct")
        @compileError("zigexec." ++ stage ++ ": expected a function or a callback struct type declaring pub fn call(self, ...); got " ++ @typeName(F));
    if (@hasDecl(F, "__zigexec_call_tuple")) return;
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
    if (@hasDecl(F, "__zigexec_function")) {
        const prefix_types = @typeInfo(F.__zigexec_prefix).@"struct".field_types;
        checkFunctionParameters(@TypeOf(F.__zigexec_function), prefix_types, Args, @typeName(F), stage);
    } else if (!@hasDecl(F, "__zigexec_call_tuple")) {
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

pub fn isSender(comptime S: type) bool {
    if (@typeInfo(S) != .@"struct") return false;
    if (!@hasDecl(S, "Values") or !@hasDecl(S, "Operation") or !@hasDecl(S, "connectInto")) return false;
    return @TypeOf(S.Values) == type and
        @typeInfo(S.Values) == .@"struct" and @typeInfo(S.Values).@"struct".is_tuple and
        @typeInfo(@TypeOf(S.Operation)) == .@"fn" and @typeInfo(@TypeOf(S.connectInto)) == .@"fn";
}

pub fn requireSender(comptime S: type, comptime F: type, comptime stage: []const u8) void {
    if (isSender(S)) return;
    @compileError("zigexec." ++ stage ++ ": " ++ @typeName(F) ++ " must return a sender or !sender (Values, Operation(R), connectInto); got " ++ @typeName(S));
}

const ScopeProbeSender = struct {
    pub const Values = @Tuple(&.{i64});
    pub fn Operation(comptime R: type) type {
        _ = R;
        return struct {
            pub fn start(_: *@This()) void {}
        };
    }
    pub fn connectInto(_: @This(), _: anytype, _: anytype) void {}
};

fn isSelfParam(comptime Param: ?type, comptime Self: type, comptime allow_mut: bool) bool {
    const P = Param orelse return false;
    if (allow_mut) return P == *Self;
    return P == Self or P == *const Self;
}

/// P3815 scope_association concept: default-initializable (disengaged),
/// movable via `take(*Self) Self`, `deinit(*Self) void`, `isEngaged(self) bool`,
/// and `tryAssociate(self) Self`.
pub fn isScopeAssociation(comptime A: type) bool {
    const info = @typeInfo(A);
    if (info != .@"struct") return false;
    for (info.@"struct".field_attrs) |attrs| {
        if (attrs.default_value_ptr == null) return false;
    }
    if (!@hasDecl(A, "isEngaged") or @typeInfo(@TypeOf(A.isEngaged)) != .@"fn") return false;
    const engaged_fn = @typeInfo(@TypeOf(A.isEngaged)).@"fn";
    if (engaged_fn.param_types.len != 1 or !isSelfParam(engaged_fn.param_types[0], A, false) or engaged_fn.return_type != bool) return false;

    if (!@hasDecl(A, "tryAssociate") or @typeInfo(@TypeOf(A.tryAssociate)) != .@"fn") return false;
    const retry_fn = @typeInfo(@TypeOf(A.tryAssociate)).@"fn";
    if (retry_fn.param_types.len != 1 or !isSelfParam(retry_fn.param_types[0], A, false) or retry_fn.return_type != A) return false;

    if (!@hasDecl(A, "take") or @typeInfo(@TypeOf(A.take)) != .@"fn") return false;
    const take_fn = @typeInfo(@TypeOf(A.take)).@"fn";
    if (take_fn.param_types.len != 1 or !isSelfParam(take_fn.param_types[0], A, true) or take_fn.return_type != A) return false;

    if (!@hasDecl(A, "deinit") or @typeInfo(@TypeOf(A.deinit)) != .@"fn") return false;
    const deinit_fn = @typeInfo(@TypeOf(A.deinit)).@"fn";
    if (deinit_fn.param_types.len != 1 or !isSelfParam(deinit_fn.param_types[0], A, true) or deinit_fn.return_type != void) return false;

    return true;
}

pub fn requireScopeAssociation(comptime A: type, comptime stage: []const u8) void {
    if (isScopeAssociation(A)) return;
    @compileError("zigexec." ++ stage ++ ": " ++ @typeName(A) ++ " must satisfy P3815 scope_association (default-initializable, isEngaged, tryAssociate, take, deinit)");
}

/// P3149 + P3815 scope_token concept: copyable struct declaring
/// `tryAssociate(self) Assoc` (where `Assoc` satisfies `scope_association`)
/// and `wrap(self, sender) Sender`.
pub fn isScopeToken(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "tryAssociate") or @typeInfo(@TypeOf(T.tryAssociate)) != .@"fn") return false;
    const assoc_fn = @typeInfo(@TypeOf(T.tryAssociate)).@"fn";
    if (assoc_fn.param_types.len != 1 or !isSelfParam(assoc_fn.param_types[0], T, false)) return false;
    const Assoc = assoc_fn.return_type orelse return false;
    if (!isScopeAssociation(Assoc)) return false;

    if (!@hasDecl(T, "wrap") or @typeInfo(@TypeOf(T.wrap)) != .@"fn") return false;
    const wrap_fn = @typeInfo(@TypeOf(T.wrap)).@"fn";
    if (wrap_fn.param_types.len != 2 or !isSelfParam(wrap_fn.param_types[0], T, false)) return false;
    const Wrapped = @TypeOf(@as(T, undefined).wrap(@as(ScopeProbeSender, undefined)));
    return isSender(Wrapped);
}

pub fn requireScopeToken(comptime T: type, comptime stage: []const u8) void {
    if (@typeInfo(T) != .@"struct")
        @compileError("zigexec." ++ stage ++ ": expected a P3149/P3815 scope_token struct declaring tryAssociate and wrap; got " ++ @typeName(T));
    if (!@hasDecl(T, "tryAssociate") or @typeInfo(@TypeOf(T.tryAssociate)) != .@"fn")
        @compileError("zigexec." ++ stage ++ ": scope token " ++ @typeName(T) ++ " must declare pub fn tryAssociate(self) Assoc");
    const assoc_fn = @typeInfo(@TypeOf(T.tryAssociate)).@"fn";
    if (assoc_fn.param_types.len != 1 or !isSelfParam(assoc_fn.param_types[0], T, false))
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(T) ++ ".tryAssociate must take self");
    const Assoc = assoc_fn.return_type orelse
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(T) ++ ".tryAssociate must return a concrete scope_association type");
    requireScopeAssociation(Assoc, stage);
    if (!@hasDecl(T, "wrap") or @typeInfo(@TypeOf(T.wrap)) != .@"fn")
        @compileError("zigexec." ++ stage ++ ": scope token " ++ @typeName(T) ++ " must declare pub fn wrap(self, sender) Sender");
    const wrap_fn = @typeInfo(@TypeOf(T.wrap)).@"fn";
    if (wrap_fn.param_types.len != 2 or !isSelfParam(wrap_fn.param_types[0], T, false))
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(T) ++ ".wrap must take (self, sender)");
    const Wrapped = @TypeOf(@as(T, undefined).wrap(@as(ScopeProbeSender, undefined)));
    if (!isSender(Wrapped))
        @compileError("zigexec." ++ stage ++ ": " ++ @typeName(T) ++ ".wrap must return a sender; got " ++ @typeName(Wrapped));
}
