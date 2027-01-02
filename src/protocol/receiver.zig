//! A typed receiver takes Errors!Values by value. Generic receivers can
//! forward the same result while preserving its error set.
fn Target(comptime R: type) type {
    return if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
}

fn acceptsSelf(comptime R: type, comptime param: ?type) bool {
    const T = Target(R);
    const Self = param orelse return true;
    return Self == T or Self == *const T or (R == *T and Self == *T);
}

pub fn EnvOf(comptime R: type) type {
    const T = Target(R);
    if (!@hasDecl(T, "getEnv") or @typeInfo(@TypeOf(T.getEnv)) != .@"fn")
        @compileError("zigexec.receiver: provide getEnv() returning an Env");
    const f = @typeInfo(@TypeOf(T.getEnv)).@"fn";
    if (f.param_types.len != 1 or !acceptsSelf(R, f.param_types[0]) or f.return_type == null or f.return_type == void)
        @compileError("zigexec.receiver: provide getEnv() returning an Env");
    return f.return_type.?;
}

pub fn ValueParameter(comptime R: type) ?type {
    const T = Target(R);
    if (!@hasDecl(T, "setValue") or @typeInfo(@TypeOf(T.setValue)) != .@"fn")
        @compileError("zigexec.receiver: provide setValue(self, result: Errors!Values) void");
    const signature = @typeInfo(@TypeOf(T.setValue)).@"fn";
    if (signature.param_types.len != 2 or !acceptsSelf(R, signature.param_types[0]) or signature.return_type != void)
        @compileError("zigexec.receiver: expected setValue(self, result) void");
    return signature.param_types[1];
}

pub fn requireReceiver(comptime Values: type, comptime R: type) void {
    _ = EnvOf(R);
    if (ValueParameter(R)) |Result| {
        if (@typeInfo(Result) != .error_union)
            @compileError("zigexec.receiver: setValue must accept an error union");
        if (@typeInfo(Result).error_union.payload != Values)
            @compileError("zigexec.receiver: incompatible setValue success payload");
    }
}

pub fn requireStopped(comptime R: type) void {
    const T = Target(R);
    if (@hasDecl(T, "setStopped") and @typeInfo(@TypeOf(T.setStopped)) == .@"fn") {
        const f = @typeInfo(@TypeOf(T.setStopped)).@"fn";
        if (f.param_types.len == 1 and acceptsSelf(R, f.param_types[0]) and f.return_type == void) return;
    }
    @compileError("zigexec.receiver: provide setStopped(self) void for stopped completion");
}
