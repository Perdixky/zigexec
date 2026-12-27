/// Materialize literals using the corresponding callback parameter when known.
/// `just` and generic parameters have no hint and use the default numeric types.
pub fn RuntimeTuple(comptime T: type, comptime params: []const ?type) type {
    if (@typeInfo(T) != .@"struct" or !@typeInfo(T).@"struct".is_tuple)
        @compileError("zigexec: expected a tuple literal such as .{value} or .{}");
    const fields = @typeInfo(T).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |field, i| {
        const param = if (i < params.len) params[i] else null;
        types[i] = switch (@typeInfo(field)) {
            .comptime_int => param orelse i64,
            .comptime_float => param orelse f64,
            .enum_literal, .null => param orelse field,
            else => field,
        };
    }
    return @Tuple(&types);
}

/// Scalar shorthand for just(value); tuple input still represents many values.
pub fn ValueTuple(comptime T: type) type {
    return RuntimeTuple(if (isTuple(T)) T else @Tuple(&.{T}), &.{});
}

pub fn isTuple(comptime T: type) bool {
    // .{} has the empty anonymous struct type on Zig master.
    return @typeInfo(T) == .@"struct" and (@typeInfo(T).@"struct".is_tuple or T == @TypeOf(.{}));
}

/// Flatten the success tuples of a fixed collection in input order.
pub fn AllValues(comptime Senders: type) type {
    var count: usize = 0;
    for (@typeInfo(Senders).@"struct".field_types) |f| count += @typeInfo(f.Values).@"struct".field_types.len;
    var types: [count]type = undefined;
    var i: usize = 0;
    for (@typeInfo(Senders).@"struct".field_types) |f| {
        for (@typeInfo(f.Values).@"struct".field_types) |v| {
            types[i] = v;
            i += 1;
        }
    }
    return @Tuple(&types);
}
