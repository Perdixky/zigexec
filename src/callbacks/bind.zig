const tuple = @import("../meta/tuple.zig");
const workarounds = @import("../detail/workarounds.zig");

/// Statically retain a function's identity and bind a prefix of runtime values.
/// Remaining arguments come from the upstream sender, with generic specialization.
pub fn Bind(comptime function: anytype, comptime prefix_types: anytype) type {
    return Bound(function, tuple.Values(prefix_types));
}

pub fn Inferred(comptime function: anytype, comptime Args: type) type {
    const F = @TypeOf(function);
    const FT = if (@typeInfo(F) == .pointer) @typeInfo(F).pointer.child else F;
    return Bound(function, tuple.RuntimeTuple(Args, @typeInfo(FT).@"fn".param_types));
}

pub fn Bound(comptime function: anytype, comptime Prefix: type) type {
    return struct {
        prefix: Prefix,
        pub const __zigexec_function = function;
        pub fn callTuple(self: @This(), args: anytype) @TypeOf(@call(.auto, function, @as(workarounds.TupleConcatTypeWorkaround(Prefix, @TypeOf(args)), undefined))) {
            return @call(.auto, function, self.prefix ++ args);
        }
    };
}

pub fn bind(comptime function: anytype, prefix: anytype) Inferred(function, @TypeOf(prefix)) {
    return .{ .prefix = prefix };
}
