const std = @import("std");
const Address = @import("endpoint.zig").Address;

/// Peer and fragment metadata travel with the message, not the execution environment.
pub const Context = struct {
    peer: ?Address = null,
    message_id: ?u64 = null,
    end_of_message: bool = true,
    total_bytes: ?usize = null,
    truncated: bool = false,
};

pub fn Message(comptime Metadata: type) type {
    return struct {
        payload: []const u8,
        context: Context = .{},
        metadata: Metadata = if (Metadata == void) {} else undefined,
    };
}

pub fn Slot(comptime Metadata: type) type {
    return struct {
        storage: []u8,
        message: Message(Metadata) = .{ .payload = "" },
    };
}

pub const ReceiveOptions = struct { partial: bool = false };
pub const ReceiveResult = enum { message, fragment, eof };
