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

/// A value with an ordinary destructor owns its resources. Sender facades
/// expose conditional lifecycle methods for their implementation instead.
pub fn isOwnedValue(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => (@hasDecl(T, "owned_value") and T.owned_value) or isChannelOwned(T) or
            (!@hasDecl(T, "__zigexec_facade") and !hasBorrowedMarker(T) and
                (hasMove(T) or (@hasDecl(T, "deinit") and @TypeOf(T.deinit) == fn (*T) void))),
        else => false,
    };
}

/// A raw move consumes the source slot. It is uninitialized afterwards;
/// a custom move can instead leave a valid, empty handle for deinit.
fn moveOut(source: anytype) @TypeOf(source.*) {
    const result = source.*;
    source.* = undefined;
    return result;
}

/// Transfer a single owner. A sender controls its own representation just
/// like a handle, without applying result traits to its implementation fields.
pub inline fn moveSlot(source: anytype) @TypeOf(source.*) {
    if (comptime hasMove(@TypeOf(source.*))) return source.move();
    return moveOut(source);
}

/// Only a consuming edge relocates the payload. Transparent adaptors
/// forward its address. A pointer value never moves the pointed-to object.
pub fn moveValue(source: anytype) @TypeOf(source.*) {
    const T = @TypeOf(source.*);
    if (comptime @typeInfo(@TypeOf(source)).pointer.attrs.@"const") {
        if (comptime containsOwned(T))
            @compileError("zigexec.moveValue: owned results require a mutable source slot");
        // Non-owning completions can be forwarded from immutable storage.
        return source.*;
    }
    if (comptime !containsOwned(T)) return moveOut(source);
    if (comptime isOwnedValue(T)) return moveSlot(source);
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            var result = source.*;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (containsOwned(Field)) {
                    @field(result, name) = moveValue(&@field(source, name));
                }
            }
            break :blk result;
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) @compileError("zigexec.moveValue: owned values require a tagged union");
            break :blk switch (source.*) {
                inline else => |*payload, tag| @unionInit(T, @tagName(tag), moveValue(payload)),
            };
        },
        .optional => |info| if (source.*) |*payload| blk: {
            const result = moveValue(payload);
            // Preserve the empty state supplied by a custom move hook.
            if (comptime !hasMove(info.child)) source.* = null;
            break :blk result;
        } else null,
        .error_union => if (source.*) |*payload| moveValue(payload) else |err| err,
        .array => blk: {
            // Preserve the sentinel when moving an array that has one.
            var result = source.*;
            for (source, &result) |*from, *to| to.* = moveValue(from);
            break :blk result;
        },
        else => unreachable,
    };
}

/// A unique handle may be nested in a completion tuple, e.g. a receive's ?T.
/// Pointers are borrowed references and never imply ownership of their target.
pub fn containsOwned(comptime T: type) bool {
    return matchesAny(T, isOwnedValue);
}

/// Dispose of an undelivered success value. The receiver owns the transfer
/// even though the tuple storage is borrowed. A marked handle is a leaf:
/// its deinit is solely responsible for any nested handles.
pub fn discardOwned(value: anytype) void {
    const T = @typeInfo(@TypeOf(value)).pointer.child;
    if (comptime !containsOwned(T)) return;
    if (comptime isOwnedValue(T) and @hasDecl(T, "deinit")) {
        value.deinit();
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

/// A move transfers a pointer, never its allocation. In safety builds catch
/// direct references into storage that is about to be reclaimed. Do not
/// dereference a user pointer or try to infer the lifetime of a heap buffer.
pub fn assertDetached(values: anytype, operation: anytype) void {
    const T = @TypeOf(values.*);
    if (comptime !@import("std").debug.runtime_safety or !containsPointer(T) or borrowsOperation(T)) return;
    if (@inComptime()) return;
    if (pointsInside(values, @intFromPtr(operation), @sizeOf(@TypeOf(operation.*))))
        @panic("zigexec: result points into retiring operation storage; transfer an owner or use caller storage");
}

fn pointsInside(value: anytype, start: usize, size: usize) bool {
    const T = @TypeOf(value.*);
    if (comptime !containsPointer(T)) return false;
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .slice and value.*.len == 0) return false;
            const address = @intFromPtr(if (p.size == .slice) value.*.ptr else value.*);
            return address -% start < size;
        },
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |name, Field| {
                if (comptime containsPointer(Field)) {
                    if (pointsInside(&@field(value, name), start, size)) return true;
                }
            }
        },
        .@"union" => |u| if (u.tag_type != null) {
            switch (value.*) {
                inline else => |*payload| return pointsInside(payload, start, size),
            }
        },
        .optional => if (value.*) |*payload| return pointsInside(payload, start, size),
        .error_union => if (value.*) |*payload| return pointsInside(payload, start, size) else |_| {},
        .array => for (value) |*item| {
            if (pointsInside(item, start, size)) return true;
        },
        else => {},
    }
    return false;
}

test "detachment checks nested pointer values without following external pointers" {
    const t = @import("std").testing;
    var storage: [32]u8 = undefined;
    const base = @intFromPtr(&storage);
    const Item = union(enum) { bytes: ?[]const u8, number: usize };
    var result = [_]Item{ .{ .number = base }, .{ .bytes = storage[2..] } };
    try t.expect(pointsInside(&result, base, storage.len));
    result[1] = .{ .bytes = "external" };
    try t.expect(!pointsInside(&result, base, storage.len));
}
