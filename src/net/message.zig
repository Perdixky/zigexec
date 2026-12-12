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
    return union(enum) {
        message: Message(Metadata),
        fragment: Message(Metadata),
        eof,
    };
}

pub const ReceiveOptions = struct { partial: bool = false };

/// Independently stored payload backed by a `BufferLease` (allocator, pool, or
/// custom release hook). Moving it via `take()` leaves the previous handle empty.
pub fn OwnedMessage(comptime Metadata: type) type {
    if (!@import("../execution/value_traits.zig").isIndependent(Metadata))
        @compileError("messagesOwned requires metadata with independent value storage");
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
        pub fn isOwned(self: @This()) bool {
            return self.lease.isOwned();
        }
        pub fn take(self: *@This()) @This() {
            const item = self.*;
            self.lease = .{};
            self.frame.payload = "";
            return item;
        }
        pub fn deinit(self: *@This()) void {
            self.lease.release();
            self.frame.payload = "";
        }
    };
}

pub const OwnedBacking = union(enum) {
    allocator: *const std.mem.Allocator,
    pool: *BufferPool,
};

/// Offer an owned handle for the duration of push. A recipient can take it
/// during a successful admission, otherwise the source releases it.
pub fn OwnedSource(comptime Source: type, comptime Metadata: type) type {
    const fluent = @import("../execution/sender.zig");
    const pipeline_source = @import("../pipeline/source.zig");
    const core = @import("../execution/protocol.zig");
    const Frame = Message(Metadata);
    const Owned = OwnedMessage(Metadata);
    return struct {
        source: Source,
        backing: OwnedBacking,
        pub const Item = *Owned;

        pub fn feed(self: @This(), consumer: anytype) @TypeOf(@as(Source, undefined).feed(@as(Adapter(@TypeOf(consumer)), undefined))) {
            return self.source.feed(Adapter(@TypeOf(consumer)){ .consumer = consumer, .backing = self.backing });
        }

        fn Adapter(comptime C: type) type {
            const Push = @TypeOf(@as(C, undefined).push(@as(Item, undefined)));
            return struct {
                consumer: C,
                backing: OwnedBacking,

                pub fn wantsInput(self: @This()) bool {
                    return !@hasDecl(C, "wantsInput") or self.consumer.wantsInput();
                }
                pub fn push(self: @This(), frame: Frame) fluent.Sender(Transfer) {
                    return fluent.asSender(Transfer{ .adapter = self, .frame = frame });
                }
                pub fn finish(self: @This()) @TypeOf(@as(C, undefined).finish()) {
                    return self.consumer.finish();
                }

                const Transfer = struct {
                    adapter: ThisAdapter(),
                    frame: Frame,
                    pub const Values = @Tuple(&.{pipeline_source.Flow});

                    pub fn connectInto(self: Transfer, out: anytype, receiver: anytype) void {
                        out.* = .{ .spec = self, .receiver = .init(receiver) };
                    }
                    pub fn Operation(comptime R: type) type {
                        return struct {
                            spec: Transfer,
                            receiver: core.TypedReceiver(Values, R),
                            result: core.Completion(Values) = undefined,
                            item: Owned = undefined,
                            child: core.OperationOf(Push, *@This()) = undefined,
                            const Op = @This();

                            pub fn start(self: *Op) void {
                                if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                                self.item = switch (self.spec.adapter.backing) {
                                    .allocator => |alloc| Owned.init(alloc.*, self.spec.frame),
                                    .pool => |pool| Owned.initFromPool(pool, self.spec.frame),
                                } catch |err| return self.receiver.setError(err);
                                core.connectChild(&self.child, self.spec.adapter.consumer.push(&self.item), self);
                                self.child.start();
                            }
                            pub fn getEnv(self: *Op) core.EnvOf(R) {
                                return self.receiver.getEnv();
                            }
                            pub fn setValue(self: *Op, values: *const Values) void {
                                self.retire(.{ .value = values.* });
                            }
                            pub fn setError(self: *Op, err: anyerror) void {
                                self.retire(.{ .err = err });
                            }
                            pub fn setStopped(self: *Op) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: *Op, result: core.Completion(Values)) void {
                                self.result = result;
                                core.cleanupOperation(&self.child, core.CleanupContinuation.init(self, finishRetire));
                            }
                            fn finishRetire(self: *Op) void {
                                self.item.deinit();
                                self.receiver.complete(&self.result);
                            }
                        };
                    }
                };
                fn ThisAdapter() type {
                    return @This();
                }
            };
        }
    };
}
