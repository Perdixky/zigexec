//! Unified compile-time value ownership and borrow traits.
//! Separates pointer containment, operation-scoped borrowing, independent storage,
//! and explicit channel ownership transfer while sharing one structural traversal.

fn matchesAny(comptime T: type, comptime predicate: fn (type) bool) bool {
    if (predicate(T)) return true;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_types) |Field| if (matchesAny(Field, predicate)) return true;
        },
        .@"union" => |info| {
            inline for (info.field_types) |Field| if (matchesAny(Field, predicate)) return true;
        },
        .optional => |info| return matchesAny(info.child, predicate),
        .array => |info| return matchesAny(info.child, predicate),
        .error_union => |info| return matchesAny(info.payload, predicate),
        .vector => |info| return matchesAny(info.child, predicate),
        else => {},
    }
    return false;
}

fn isPointerType(comptime T: type) bool {
    return @typeInfo(T) == .pointer;
}

fn hasBorrowedMarker(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "borrowed_result") and T.borrowed_result,
        else => false,
    };
}

/// True when T directly or recursively contains any pointer or slice.
pub fn containsPointer(comptime T: type) bool {
    return matchesAny(T, isPointerType);
}

/// True when T (or any nested struct/union/optional/array/error_union/vector)
/// declares `pub const borrowed_result = true`, indicating storage tied to an
/// enclosing operation that must not escape operation cleanup.
pub fn borrowsOperation(comptime T: type) bool {
    return matchesAny(T, hasBorrowedMarker);
}

/// True when T declares `pub const channel_owned = true`, supporting explicit
/// ownership transfer via `take()` and release via `deinit()`.
pub fn isChannelOwned(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "channel_owned") and T.channel_owned,
        else => false,
    };
}

/// A unique handle may be nested in a completion tuple, e.g. a receive's ?T.
/// Pointers are borrowed references and never imply ownership of their target.
pub fn containsOwned(comptime T: type) bool {
    return matchesAny(T, isChannelOwned);
}

/// Dispose of an undelivered success value. The receiver owns the transfer
/// even though the tuple storage is borrowed. A marked handle is a leaf:
/// its deinit is solely responsible for any nested handles.
pub fn discardOwned(value: anytype) void {
    const T = @typeInfo(@TypeOf(value)).pointer.child;
    if (comptime !containsOwned(T)) return;
    if (comptime isChannelOwned(T)) {
        var handle = value.*;
        handle.deinit();
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (comptime containsOwned(Field)) discardOwned(&@field(value, name));
            }
        },
        .@"union" => |info| {
            if (info.tag_type == null)
                @compileError("zigexec: use a tagged union or a channel_owned wrapper for unique handles");
            switch (value.*) {
                inline else => |*payload| discardOwned(payload),
            }
        },
        .optional => if (value.*) |*payload| discardOwned(payload),
        .error_union => if (value.*) |*payload| discardOwned(payload) else |_| {},
        .array => for (value) |*item| discardOwned(item),
        else => unreachable,
    }
}

/// Independently copyable data excludes unique handles, even integer IDs.
pub fn isIndependent(comptime T: type) bool {
    return !containsPointer(T) and !borrowsOperation(T) and !containsOwned(T);
}

/// True when T can be safely transferred across a queue/channel boundary: either
/// independent value data or an explicit `channel_owned` handle.
pub fn isTransferable(comptime T: type) bool {
    return isIndependent(T) or isChannelOwned(T);
}
