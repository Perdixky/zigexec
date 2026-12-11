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

pub fn Received(comptime Metadata: type) type {
    return union(enum) {
        message: Message(Metadata),
        fragment: Message(Metadata),
        eof,
    };
}

pub const ReceiveOptions = struct { partial: bool = false };

/// Independently stored payload. Moving it leaves the previous handle empty.
pub fn OwnedMessage(comptime Metadata: type) type {
    if (@import("../pipeline/pipe.zig").hasBorrow(Metadata))
        @compileError("messagesOwned requires metadata with independent value storage");
    return struct {
        pub const channel_owned = true;

        frame: Message(Metadata),
        storage: ?[]u8,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, frame: Message(Metadata)) !@This() {
            const storage = try allocator.dupe(u8, frame.payload);
            var owned = frame;
            owned.payload = storage;
            return .{ .frame = owned, .storage = storage, .allocator = allocator };
        }
        pub fn take(self: *@This()) @This() {
            const item = self.*;
            self.storage = null;
            self.frame.payload = "";
            return item;
        }
        pub fn deinit(self: *@This()) void {
            if (self.storage) |storage| self.allocator.free(storage);
            self.storage = null;
            self.frame.payload = "";
        }
    };
}

/// Offer an owned handle for the duration of push. A recipient can take it
/// during a successful admission, otherwise the source releases it.
pub fn OwnedSource(comptime Source: type, comptime Metadata: type) type {
    const ex = @import("../root.zig");
    const core = @import("../execution/protocol.zig");
    const Frame = Message(Metadata);
    const Owned = OwnedMessage(Metadata);
    return struct {
        source: Source,
        allocator: *const std.mem.Allocator,
        pub const Item = *Owned;

        pub fn feed(self: @This(), consumer: anytype) @TypeOf(@as(Source, undefined).feed(@as(Adapter(@TypeOf(consumer)), undefined))) {
            return self.source.feed(Adapter(@TypeOf(consumer)){ .consumer = consumer, .allocator = self.allocator });
        }

        fn Adapter(comptime C: type) type {
            const Push = @TypeOf(@as(C, undefined).push(@as(Item, undefined)));
            return struct {
                consumer: C,
                allocator: *const std.mem.Allocator,

                pub fn wantsInput(self: @This()) bool {
                    return !@hasDecl(C, "wantsInput") or self.consumer.wantsInput();
                }
                pub fn push(self: @This(), frame: Frame) ex.Sender(Transfer) {
                    return ex.asSender(Transfer{ .adapter = self, .frame = frame });
                }
                pub fn finish(self: @This()) @TypeOf(@as(C, undefined).finish()) {
                    return self.consumer.finish();
                }

                const Transfer = struct {
                    adapter: ThisAdapter(),
                    frame: Frame,
                    pub const Values = ex.Values(.{ex.source.Flow});

                    pub fn connectInto(self: Transfer, out: anytype, receiver: anytype) void {
                        out.* = .{ .spec = self, .receiver = .init(receiver) };
                    }
                    pub fn Operation(comptime R: type) type {
                        return struct {
                            spec: Transfer,
                            receiver: ex.TypedReceiver(Values, R),
                            result: core.Completion(Values) = undefined,
                            item: Owned = undefined,
                            child: core.OperationOf(Push, *@This()) = undefined,
                            const Op = @This();

                            pub fn start(self: *Op) void {
                                if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                                self.item = Owned.init(self.spec.adapter.allocator.*, self.spec.frame) catch |err| return self.receiver.setError(err);
                                core.connectChild(&self.child, self.spec.adapter.consumer.push(&self.item), self);
                                self.child.start();
                            }
                            pub fn getEnv(self: *Op) ex.EnvOf(R) {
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
                            fn retire(self: *Op, result: ex.Completion(Values)) void {
                                core.cleanupOperation(&self.child, Retired{ .op = self, .result = result });
                            }
                            const Retired = struct {
                                op: *Op,
                                result: ex.Completion(Values),
                                pub fn run(self: @This()) void {
                                    self.op.item.deinit();
                                    self.op.result = self.result;
                                    self.op.receiver.complete(&self.op.result);
                                }
                            };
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
