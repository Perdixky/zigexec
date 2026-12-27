//! Compiler workarounds and the conditions for retiring them.
const std = @import("std");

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
pub fn tupleConcatTypeWorkaround(comptime A: type, comptime B: type) type {
    if (!isTuple(A) or !isTuple(B))
        @compileError("zigexec workaround: tupleConcatTypeWorkaround expects tuple types");

    const a_info = @typeInfo(A).@"struct";
    const b_info = @typeInfo(B).@"struct";
    var types: [a_info.field_types.len + b_info.field_types.len]type = undefined;
    inline for (a_info.field_types, 0..) |field_type, i| types[i] = field_type;
    inline for (b_info.field_types, 0..) |field_type, i| types[a_info.field_types.len + i] = field_type;
    return @Tuple(&types);
}

/// Zig PR #37975: in zirArrayInit, taking a reference to a tuple literal
/// containing a runtime field can generate an invalid element pointer.
/// Initialize by value in caller-owned storage instead. The stable storage
/// also lets a receiver retain the pointer until cleanup.
///
/// Remove this workaround after the minimum supported Zig release contains
/// the fix, and keep the regression test below on both supported backends.
pub inline fn tupleRefWorkaround(storage: anytype, value: @typeInfo(@TypeOf(storage)).pointer.child) *const @typeInfo(@TypeOf(storage)).pointer.child {
    storage.* = value;
    return storage;
}

fn isTuple(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and (@typeInfo(T).@"struct".is_tuple or T == @TypeOf(.{}));
}

test "Zig 37974: derive concatenated tuple type without reading undefined fields" {
    const A = @Tuple(&.{u8});
    const B = @Tuple(&.{bool});
    const Args = tupleConcatTypeWorkaround(A, B);
    const prefixed = tupleConcatTypeWorkaround(@Tuple(&.{usize}), Args);

    comptime {
        const a: A = undefined;
        const b: B = undefined;
        const Combined = tupleConcatTypeWorkaround(@TypeOf(a), @TypeOf(b));
        const combined: Combined = undefined;
        _ = combined;
    }

    try std.testing.expectEqual(@as(usize, 2), @typeInfo(Args).@"struct".field_types.len);
    try std.testing.expectEqual(u8, @typeInfo(Args).@"struct".field_types[0]);
    try std.testing.expectEqual(bool, @typeInfo(Args).@"struct".field_types[1]);
    try std.testing.expectEqual(@as(usize, 3), @typeInfo(prefixed).@"struct".field_types.len);
}

test "Zig 37975: runtime tuple fields use stable caller storage" {
    const Flow = enum { more, end_input };
    const Tuple = struct { comptime u32 = 7, *u32, Flow };
    const Probe = struct {
        noinline fn init(out: *Tuple, n: *u32, more: bool) *const Tuple {
            return tupleRefWorkaround(out, .{ 7, n, if (more) .more else .end_input });
        }
    };
    var storage: Tuple = undefined;
    var n: u32 = 0;
    const first = Probe.init(&storage, &n, true);
    try std.testing.expect(first == &storage);
    try std.testing.expectEqual(7, first[0]);
    try std.testing.expect(first[1] == &n);
    try std.testing.expectEqual(Flow.more, first[2]);
    first[1].* = 42;
    try std.testing.expectEqual(42, n);
    try std.testing.expectEqual(Flow.end_input, Probe.init(&storage, &n, false)[2]);
}
