//! Shared representation for mutually exclusive operations and success tuples.
const std = @import("std");
const cleanup = @import("../execution/cleanup.zig");

pub fn needsCleanup(comptime Storage: type) bool {
    for (@typeInfo(Storage).@"union".field_types) |Op| {
        if (cleanup.needsCleanup(Op)) return true;
    }
    return false;
}

pub fn Tagged(comptime names: []const [:0]const u8, comptime types: []const type) type {
    const TagInt = std.math.IntFittingRange(0, names.len - 1);
    var tags: [names.len]TagInt = undefined;
    for (0..names.len) |i| tags[i] = @intCast(i);
    const Tag = @Enum(TagInt, .exhaustive, names, &tags);
    return @Union(.auto, Tag, names, types, &@splat(.{}));
}

/// A receiver has one Values tuple. Use the first branch name for each
/// distinct signature and forward a common tuple without wrapping it.
pub fn Success(comptime fields: anytype) type {
    const senders = fields.field_types;
    var types: [senders.len]type = undefined;
    var names: [senders.len][:0]const u8 = undefined;
    var count: usize = 0;
    for (senders, fields.field_names) |S, name| {
        for (types[0..count]) |T| {
            if (S.Values == T) break;
        } else {
            types[count] = S.Values;
            names[count] = name;
            count += 1;
        }
    }
    const common = count == 1;
    const V = if (common) types[0] else @Tuple(&.{Tagged(names[0..count], types[0..count])});
    return struct {
        pub const Values = V;
        pub const uniform = common;

        pub fn pack(values: anytype) V {
            const moveValue = @import("../execution/value_traits.zig").moveValue;
            if (common) return moveValue(values);
            inline for (senders, fields.field_names) |S, name| {
                if (@TypeOf(values.*) == S.Values)
                    return .{@unionInit(@FieldType(V, "0"), name, moveValue(values))};
            }
            unreachable;
        }
    };
}
