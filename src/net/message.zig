const std = @import("std");
const traits = @import("../protocol/ownership.zig");
const Address = @import("endpoint.zig").Address;
const buffer_lease = @import("buffer_lease.zig");

pub const BufferLease = buffer_lease.BufferLease;
pub const BufferPool = buffer_lease.BufferPool;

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

pub fn Received(comptime Metadata: type) type {
    return union(enum) {
        message: Message(Metadata),
        fragment: Message(Metadata),
        eof,

        pub fn fromFrame(value: ?Message(Metadata)) @This() {
            const item = value orelse return .eof;
            return if (item.context.end_of_message and item.context.message_id == null)
                .{ .message = item }
            else
                .{ .fragment = item };
        }

        /// Both messages and fragments carry a frame. Only EOF yields null.
        pub fn frame(self: @This()) ?Message(Metadata) {
            return switch (self) {
                .message, .fragment => |item| item,
                .eof => null,
            };
        }
    };
}

/// Move the backing allocation and the view together. The payload can be
/// a sub-slice of a larger read (e.g. after a length prefix).
pub fn OwnedReceive(comptime Metadata: type) type {
    if (!traits.isIndependent(Metadata))
        @compileError("OwnedReceive requires metadata with independent value storage");
    return struct {
        pub const channel_owned = true;
        event: Received(Metadata) = .eof,
        lease: BufferLease = .{},
        const Self = @This();

        pub fn frame(self: *const Self) ?Message(Metadata) {
            self.lease.assertLive();
            return self.event.frame();
        }
        pub fn move(self: *Self) Self {
            const result = Self{ .event = self.event, .lease = self.lease.move() };
            self.event = .eof;
            return result;
        }
        pub fn deinit(self: *Self) void {
            self.lease.release();
            self.event = .eof;
        }
    };
}

pub const ReceiveOptions = struct { partial: bool = false };

/// Independently stored payload backed by a `BufferLease`. Pass a pool's
/// allocator to reuse storage. Moving the message leaves the old handle empty.
pub fn OwnedMessage(comptime Metadata: type) type {
    if (!traits.isIndependent(Metadata))
        @compileError("OwnedMessage requires metadata with independent value storage");
    return struct {
        pub const channel_owned = true;

        frame: Message(Metadata),
        lease: BufferLease = .{},

        pub fn init(allocator: std.mem.Allocator, frame: Message(Metadata)) !@This() {
            const lease = try BufferLease.dupeAllocator(allocator, frame.payload);
            return initWithLease(lease, frame);
        }
        pub fn initWithLease(lease: BufferLease, frame: Message(Metadata)) @This() {
            var owned = frame;
            owned.payload = lease.bytes();
            return .{ .frame = owned, .lease = lease };
        }
        const Owned = @This();
        pub fn isOwned(self: @This()) bool {
            return self.lease.isOwned();
        }
        pub const take = move;
        pub fn move(self: *@This()) @This() {
            const item = Owned{ .frame = self.frame, .lease = self.lease.move() };
            self.frame.payload = "";
            return item;
        }
        pub fn deinit(self: *@This()) void {
            self.lease.release();
            self.frame.payload = "";
        }
    };
}
