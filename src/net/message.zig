const std = @import("std");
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
    return ReceiveResult(Metadata, false);
}

pub fn Borrowed(comptime Metadata: type) type {
    return ReceiveResult(Metadata, true);
}

fn ReceiveResult(comptime Metadata: type, comptime borrowed: bool) type {
    return union(enum) {
        message: Message(Metadata),
        fragment: Message(Metadata),
        eof,

        pub const borrowed_result = borrowed;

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

pub const ReceiveOptions = struct { partial: bool = false };

/// Independently stored payload backed by a `BufferLease` (allocator, pool, or
/// custom release hook). Moving it via `move()` leaves the previous handle empty.
pub fn OwnedMessage(comptime Metadata: type) type {
    if (!@import("../execution/value_traits.zig").isIndependent(Metadata))
        @compileError("OwnedMessage requires metadata with independent value storage");
    return struct {
        pub const channel_owned = true;

        frame: Message(Metadata),
        lease: BufferLease = .{},

        pub fn init(allocator: std.mem.Allocator, frame: Message(Metadata)) !@This() {
            const lease = try BufferLease.dupeAllocator(allocator, frame.payload);
            return initWithLease(lease, frame);
        }
        pub fn initFromPool(pool: *BufferPool, frame: Message(Metadata)) !@This() {
            const lease = try pool.dupe(frame.payload);
            return initWithLease(lease, frame);
        }
        pub fn initWithLease(lease: BufferLease, frame: Message(Metadata)) @This() {
            var owned = frame;
            owned.payload = lease.bytes();
            return .{ .frame = owned, .lease = lease };
        }
        const Owned = @This();
        const fluent = @import("../execution/sender.zig");
        pub const Borrow = struct {
            pub const borrowed_result = true;
            item: *Owned,
        };
        pub const Hold = fluent.Sender(Held);
        /// Transfer the lease to an operation. A continuation can borrow the
        /// frame for asynchronous I/O or transfer it to a channel.
        pub fn hold(self: Owned) Hold {
            return fluent.asSender(Held{ .item = self });
        }
        const Held = struct {
            item: Owned,
            pub const Values = @Tuple(&.{Borrow});
            pub fn deinit(self: *Held) void {
                self.item.deinit();
            }
            pub fn connectInto(self: Held, out: anytype, receiver: anytype) void {
                out.* = .{ .item = self.item, .receiver = .init(receiver) };
            }
            pub fn Operation(comptime R: type) type {
                return struct {
                    item: Owned,
                    receiver: @import("../execution/protocol.zig").TypedReceiver(Values, R),
                    output: Values = undefined,
                    pub fn start(self: *@This()) void {
                        if (!self.item.isOwned()) return self.receiver.setStopped();
                        self.output = .{.{ .item = &self.item }};
                        self.receiver.setValue(&self.output);
                    }
                    pub fn deinit(self: *@This()) void {
                        self.item.deinit();
                    }
                };
            }
        };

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
