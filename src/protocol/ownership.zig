//! Ownership and transfer declarations on completion values.
const structure = @import("../meta/structure.zig");
const matchesAny = structure.matchesAny;
const containsPointer = structure.containsPointer;

/// True when T declares `pub const channel_owned = true`, supporting explicit
/// ownership transfer through the channel boundary.
pub fn isChannelOwned(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "channel_owned") and T.channel_owned,
        else => false,
    };
}

pub fn hasMove(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "move") and @TypeOf(T.move) == fn (*T) T,
        else => false,
    };
}

pub fn hasDestructor(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "deinit") and @TypeOf(T.deinit) == fn (*T) void,
        else => false,
    };
}

/// A value with an ordinary destructor owns its resources. Sender facades
/// expose conditional lifecycle methods for their implementation instead.
pub fn isOwnedValue(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => isChannelOwned(T) or
            (!@import("sender.zig").isFacade(T) and
                (hasMove(T) or hasDestructor(T))),
        else => false,
    };
}

/// A unique handle may be nested in a completion tuple, e.g. a receive's ?T.
/// Pointers are borrowed references and never imply ownership of their target.
pub fn containsOwned(comptime T: type) bool {
    return matchesAny(T, isOwnedValue);
}

/// Independently copyable data excludes unique handles, even integer IDs.
pub fn isIndependent(comptime T: type) bool {
    return !containsPointer(T) and !containsOwned(T);
}

/// True when T can be safely transferred across a queue/channel boundary: either
/// independent value data or an explicit `channel_owned` handle.
pub fn isTransferable(comptime T: type) bool {
    return isIndependent(T) or isChannelOwned(T);
}
