//! Compiler workarounds and the conditions for retiring them.
const std = @import("std");
const isTuple = @import("../meta/tuple.zig").isTuple;

/// Zig 0.18.0-dev.2015 lazyImport requests a name instead of a hash on
/// first fetch, and returns the caller's build.zig for nested packages.
/// Call b.dependency first to handle fetching. Remove this lookup when
/// lazyImport resolves the named child in both root and nested builds.
pub inline fn lazyImportWorkaround(b: *std.Build, comptime caller: type, comptime name: []const u8) ?type {
    const runner = @import("root");
    if (caller == runner.root) return b.lazyImport(caller, name);

    const packages = runner.dependencies.packages;
    inline for (@typeInfo(packages).@"struct".decl_names) |key| {
        const parent = @field(packages, key);
        if (!@hasDecl(parent, "build_zig") or parent.build_zig != caller) continue;
        inline for (parent.deps) |dep| {
            if (comptime std.mem.eql(u8, dep[0], name)) {
                const child = @field(packages, dep[1]);
                return if (@hasDecl(child, "build_zig")) child.build_zig else null;
            }
        }
    }
    @compileError("missing build dependency: " ++ name);
}

/// Build the type produced by concatenating two tuples without evaluating
/// tuple `++` on `undefined` values. Zig PR #37974 fixes comptime tuple
/// concatenation by reading aggregate fields with `fieldValue`.
///
/// Remove this workaround after the minimum supported Zig release contains
/// that fix. Runtime tuple concatenation stays at its call site.
pub fn TupleConcatTypeWorkaround(comptime A: type, comptime B: type) type {
    if (!isTuple(A) or !isTuple(B))
        @compileError("zigexec workaround: TupleConcatTypeWorkaround expects tuple types");

    const a_info = @typeInfo(A).@"struct";
    const b_info = @typeInfo(B).@"struct";
    var types: [a_info.field_types.len + b_info.field_types.len]type = undefined;
    inline for (a_info.field_types, 0..) |field_type, i| types[i] = field_type;
    inline for (b_info.field_types, 0..) |field_type, i| types[a_info.field_types.len + i] = field_type;
    return @Tuple(&types);
}

test "Zig 37974: derive concatenated tuple type without reading undefined fields" {
    const A = @Tuple(&.{u8});
    const B = @Tuple(&.{bool});
    const Args = TupleConcatTypeWorkaround(A, B);
    const prefixed = TupleConcatTypeWorkaround(@Tuple(&.{usize}), Args);

    comptime {
        const a: A = undefined;
        const b: B = undefined;
        const Combined = TupleConcatTypeWorkaround(@TypeOf(a), @TypeOf(b));
        const combined: Combined = undefined;
        _ = combined;
    }

    try std.testing.expectEqual(@as(usize, 2), @typeInfo(Args).@"struct".field_types.len);
    try std.testing.expectEqual(u8, @typeInfo(Args).@"struct".field_types[0]);
    try std.testing.expectEqual(bool, @typeInfo(Args).@"struct".field_types[1]);
    try std.testing.expectEqual(@as(usize, 3), @typeInfo(prefixed).@"struct".field_types.len);
}
