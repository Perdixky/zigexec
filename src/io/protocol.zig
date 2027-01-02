//! Extension points for blocking jobs and byte streams.
const sender = @import("../protocol/sender.zig");

pub fn hasDiscard(comptime Spec: type) bool {
    if (!@hasDecl(Spec, "discard") or @TypeOf(Spec.discard) == @TypeOf(null)) return false;
    if (@TypeOf(@as(Spec, undefined).discard(@as(Spec.Values, undefined))) != void)
        @compileError("zigexec.io.Worker: expected discard(self, Values) void");
    return true;
}

pub fn JobValues(comptime Spec: type, comptime detached: bool) type {
    if (!@hasDecl(Spec, "Values") or !@import("../meta/tuple.zig").isTuple(Spec.Values) or !@hasDecl(Spec, "run"))
        @compileError("zigexec.io.Worker: declare a Values tuple and run(self) !Values");
    const Result = @TypeOf(@as(Spec, undefined).run());
    if (@typeInfo(Result) != .error_union or @typeInfo(Result).error_union.payload != Spec.Values)
        @compileError("zigexec.io.Worker: expected run(self) !Values");
    if (!hasDiscard(Spec) and detached)
        @compileError("zigexec.io.Worker: detached jobs require discard(self, Values) void");
    return Spec.Values;
}

fn ByteCount(comptime S: type, comptime method: []const u8) type {
    if (!sender.isSender(S) or S.Values != @Tuple(&.{usize}))
        @compileError("zigexec.io.copy: " ++ method ++ " must return a sender of usize");
    return S;
}

pub fn ReadSomeOf(comptime Reader: type) type {
    return ByteCount(@TypeOf(@as(Reader, undefined).readSome(@as([]u8, undefined))), "readSome");
}

pub fn WriteAllOf(comptime Writer: type) type {
    return ByteCount(@TypeOf(@as(Writer, undefined).writeAll(@as([]const u8, undefined))), "writeAll");
}

pub fn OnBytesOf(comptime Handler: type) type {
    const S = @TypeOf(@as(Handler, undefined).onBytes(@as([]const u8, undefined)));
    if (!sender.isSender(S) or S.Values != @Tuple(&.{bool}))
        @compileError("zigexec.io: onBytes must return a sender of bool");
    return S;
}

pub fn preservesBytes(comptime Handler: type) bool {
    const H = if (@typeInfo(Handler) == .pointer) @typeInfo(Handler).pointer.child else Handler;
    if (!@hasDecl(H, "preserveBytes")) return false;
    if (@TypeOf(@as(Handler, undefined).preserveBytes(@as([]const u8, undefined))) != void)
        @compileError("zigexec.io: expected preserveBytes(self, []const u8) void");
    return true;
}
