//! Move and discard completion values, and check references before cleanup.
const traits = @import("../protocol/ownership.zig");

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
    if (comptime traits.hasMove(@TypeOf(source.*))) return source.move();
    return moveOut(source);
}

/// Transfer a value out of a source slot before handing it to a receiver.
/// Forwarding an already delivered tuple needs no further move. A pointer
/// value never moves the pointed-to object.
pub fn moveValue(source: anytype) @TypeOf(source.*) {
    const T = @TypeOf(source.*);
    if (comptime @typeInfo(@TypeOf(source)).pointer.attrs.@"const") {
        if (comptime traits.containsOwned(T))
            @compileError("zigexec.execution.ownership.moveValue: owned results require a mutable source slot");
        // Plain values can be copied from immutable storage.
        return source.*;
    }
    if (comptime !traits.containsOwned(T)) return moveOut(source);
    if (comptime traits.isOwnedValue(T)) return moveSlot(source);
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            var result = source.*;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (traits.containsOwned(Field)) {
                    @field(result, name) = moveValue(&@field(source, name));
                }
            }
            break :blk result;
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) @compileError("zigexec.execution.ownership.moveValue: owned values require a tagged union");
            break :blk switch (source.*) {
                inline else => |*payload, tag| @unionInit(T, @tagName(tag), moveValue(payload)),
            };
        },
        .optional => |info| if (source.*) |*payload| blk: {
            const result = moveValue(payload);
            // Preserve the empty state supplied by a custom move hook.
            if (comptime !traits.hasMove(info.child)) source.* = null;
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

/// Dispose of an undelivered success value. An owning handle is a leaf:
/// its deinit is solely responsible for any nested handles.
pub fn discardOwned(value: anytype) void {
    const T = @typeInfo(@TypeOf(value)).pointer.child;
    if (comptime !traits.containsOwned(T)) return;
    if (comptime traits.isOwnedValue(T) and traits.hasDestructor(T)) {
        value.deinit();
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (comptime traits.containsOwned(Field)) discardOwned(&@field(value, name));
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

/// A move transfers a pointer, never its allocation. In safety builds catch
/// direct references into storage that is about to be reclaimed. Do not
/// dereference a user pointer or try to infer the lifetime of a heap buffer.
pub fn assertDetached(values: anytype, operation: anytype) void {
    const T = @TypeOf(values.*);
    if (comptime !@import("builtin").optimize.runtimeSafety() or !@import("../meta/structure.zig").containsPointer(T)) return;
    if (@inComptime()) return;
    if (pointsInside(values, @intFromPtr(operation), @sizeOf(@TypeOf(operation.*))))
        @panic("zigexec: result points into retiring operation storage; transfer an owner or use caller storage");
}

fn pointsInside(value: anytype, start: usize, size: usize) bool {
    const T = @TypeOf(value.*);
    if (comptime !@import("../meta/structure.zig").containsPointer(T)) return false;
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .slice and value.*.len == 0) return false;
            const address = @intFromPtr(if (p.size == .slice) value.*.ptr else value.*);
            return address -% start < size;
        },
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |name, Field| {
                if (comptime @import("../meta/structure.zig").containsPointer(Field)) {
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
