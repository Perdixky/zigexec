//! Scope token and association requirements shared by associate, spawn and spawnFuture.
const isSender = @import("sender.zig").isSender;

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
    @compileError("zigexec." ++ stage ++ ": " ++ associationProblem(A));
}

fn associationProblem(comptime A: type) []const u8 {
    return @typeName(A) ++ " must satisfy P3815 scope_association (default-initializable, isEngaged, tryAssociate, take, deinit)";
}

/// P3149 + P3815 scope_token concept: copyable struct declaring
/// `tryAssociate(self) Assoc` (where `Assoc` satisfies `scope_association`)
/// and `wrap(self, sender) Sender`.
pub fn isScopeToken(comptime T: type) bool {
    return tokenProblem(T) == null;
}

pub fn requireScopeToken(comptime T: type, comptime stage: []const u8) void {
    if (tokenProblem(T)) |problem| @compileError("zigexec." ++ stage ++ ": " ++ problem);
}

fn tokenProblem(comptime T: type) ?[]const u8 {
    if (@typeInfo(T) != .@"struct")
        return "expected a P3149/P3815 scope_token struct declaring tryAssociate and wrap; got " ++ @typeName(T);
    if (!@hasDecl(T, "tryAssociate") or @typeInfo(@TypeOf(T.tryAssociate)) != .@"fn")
        return "scope token " ++ @typeName(T) ++ " must declare pub fn tryAssociate(self) Assoc";
    const assoc_fn = @typeInfo(@TypeOf(T.tryAssociate)).@"fn";
    if (assoc_fn.param_types.len != 1 or !isSelfParam(assoc_fn.param_types[0], T, false))
        return @typeName(T) ++ ".tryAssociate must take self";
    const Assoc = assoc_fn.return_type orelse
        return @typeName(T) ++ ".tryAssociate must return a concrete scope_association type";
    if (!isScopeAssociation(Assoc)) return associationProblem(Assoc);
    if (!@hasDecl(T, "wrap") or @typeInfo(@TypeOf(T.wrap)) != .@"fn")
        return "scope token " ++ @typeName(T) ++ " must declare pub fn wrap(self, sender) Sender";
    const wrap_fn = @typeInfo(@TypeOf(T.wrap)).@"fn";
    if (wrap_fn.param_types.len != 2 or !isSelfParam(wrap_fn.param_types[0], T, false))
        return @typeName(T) ++ ".wrap must take (self, sender)";
    const Wrapped = @TypeOf(@as(T, undefined).wrap(@as(ScopeProbeSender, undefined)));
    if (!isSender(Wrapped))
        return @typeName(T) ++ ".wrap must return a sender; got " ++ @typeName(Wrapped);
    return null;
}
