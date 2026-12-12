//! Network connection receive scheduling operations, separated from
//! connection ownership and framing cursor logic.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const io = @import("../io/root.zig");
const core = @import("../execution/protocol.zig");
const message = @import("message.zig");
const framing = @import("framing.zig");
const tls = @import("tls.zig");
const frame_cursor = @import("frame_cursor.zig");
const PooledSource = @import("pooled_source.zig").PooledSource;
const Address = @import("endpoint.zig").Address;
const linux = std.os.linux;
const Count = @Tuple(&.{usize});

pub fn Operations(comptime Owner: type, comptime C: type, comptime F: type) type {
    const stream = F.transport == .reliable_stream;
    const has_tls = stream and tls.available();
    const Frame = message.Message(F.Metadata);
    const Received = message.Received(F.Metadata);
    const Frames = @Tuple(&.{?Frame});
    const Cursor = if (stream) frame_cursor.FrameCursor(F) else void;

    return struct {
        pub const Consumed = if (stream) Cursor.CommitToken else void;

        pub const ReadBytes = struct {
            owner: *Owner,
            buffer: []u8,
            pub const Values = Count;
            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: ReadBytes,
                    receiver: core.TypedReceiver(Count, R),
                    child: core.OperationOf(fluent.Sender(Read), *@This()) = undefined,
                    result: Count = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) core.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.sender.buffer.len == 0) return self.setValue(&.{null});
                        core.connectChild(&self.child, fluent.asSender(Read{ .owner = self.sender.owner, .options = .{}, .storage = self.sender.buffer }), self);
                        self.child.start();
                    }
                    pub fn setValue(self: *Op, values: *const Frames) void {
                        self.result = .{if (values[0]) |frame| frame.payload.len else 0};
                        self.receiver.setValue(&self.result);
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.receiver.setError(err);
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            pub fn connectInto(self: ReadBytes, out: anytype, receiver: anytype) void {
                out.* = .{ .sender = self, .receiver = .init(receiver) };
            }
        };

        pub const Producer = struct {
            owner: *Owner,
            options: message.ReceiveOptions,
            active: bool = false,
            pending: ?Consumed = null,
            pub fn pull(self: *@This()) fluent.Sender(Read) {
                return fluent.asSender(Read{ .owner = self.owner, .held = &self.active, .options = self.options, .pending = &self.pending });
            }
            pub fn commitItem(self: *@This()) void {
                const data = &self.owner.slot.data;
                if (stream) data.receive.commit(self.pending.?, null) else data.pending_datagram = null;
                self.pending = null;
            }
            pub fn finish(self: *@This()) void {
                if (self.active) self.owner.slot.data.reader.store(false, .release);
            }
        };

        pub const Source = PooledSource(Owner, Producer, Read, Consumed);

        pub const ReceiveInto = struct {
            owner: *Owner,
            storage: []u8,
            options: message.ReceiveOptions,
            pub const Values = @Tuple(&.{Received});
            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: ReceiveInto,
                    receiver: core.TypedReceiver(Values, R),
                    child: core.OperationOf(fluent.Sender(Read), *@This()) = undefined,
                    result: Values = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) core.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        const s = self.sender;
                        core.connectChild(&self.child, fluent.asSender(Read{ .owner = s.owner, .storage = s.storage, .options = s.options }), self);
                        self.child.start();
                    }
                    pub fn setValue(self: *Op, value: *const Frames) void {
                        self.result = .{if (value[0]) |frame|
                            if (frame.context.end_of_message and frame.context.message_id == null) .{ .message = frame } else .{ .fragment = frame }
                        else
                            .eof};
                        self.receiver.setValue(&self.result);
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.receiver.setError(err);
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            pub fn connectInto(self: ReceiveInto, out: anytype, receiver: anytype) void {
                out.* = .{ .sender = self, .receiver = .init(receiver) };
            }
        };

        pub const Read = struct {
            owner: *Owner,
            options: message.ReceiveOptions,
            storage: ?[]u8 = null,
            held: ?*bool = null,
            chunk: ?*[]const u8 = null,
            pending: ?*?Consumed = null,
            pub const Values = Frames;
            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: Read,
                    receiver: core.TypedReceiver(Frames, R),
                    result: Frames = undefined,
                    acquired: bool = false,
                    direct_output: if (F == framing.ByteStream) bool else void = if (F == framing.ByteStream) false else {},
                    target: []u8 = undefined,
                    address: if (!stream) Address.SockAddr else void = if (!stream) .{} else {},
                    iovec: if (!stream) std.posix.iovec else void = undefined,
                    header: if (!stream) linux.msghdr else void = undefined,
                    child: if (stream) union {
                        recv: core.OperationOf(io.Recv(C), *Op),
                        secure: if (has_tls) core.OperationOf(tls.Drive(C), *Op) else void,
                    } else union {
                        datagram: core.OperationOf(io.RecvMsg(C), *Op),
                    } = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) core.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        const data = &self.sender.owner.slot.data;
                        const already = self.sender.chunk != null or if (self.sender.held) |held| held.* else false;
                        if (!already) {
                            if (data.reader.swap(true, .acq_rel)) return self.receiver.setError(error.ResourceBusy);
                            if (self.sender.held) |held| held.* = true else self.acquired = true;
                        }
                        self.next();
                    }
                    fn next(self: *Op) void {
                        while (true) {
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            const slot = &self.sender.owner.slot;
                            const data = &slot.data;
                            if (data.terminal.load(.acquire)) return self.finish(.{ .err = error.ConnectionTerminated });
                            if (comptime !stream) return self.datagram(slot.context(), slot.fd());
                            const cursor = &data.receive;
                            const step = cursor.step(
                                data.config,
                                self.sender.options,
                                self.sender.storage,
                                if (self.sender.chunk) |chunk| chunk.* else null,
                            ) catch |err| {
                                if (err == error.MessageBufferTooSmall) return self.finish(.{ .err = err });
                                return self.failStream(err);
                            };
                            switch (step) {
                                .frame => |decoded| {
                                    if (self.sender.pending) |pending_item|
                                        pending_item.* = decoded.commit
                                    else
                                        cursor.commit(decoded.commit, self.sender.chunk);
                                    return self.finish(.{ .value = .{decoded.message} });
                                },
                                .eof => return self.finish(.{ .value = .{null} }),
                                .need_input => |needed| if (self.sender.chunk) |chunk| {
                                    const spilled = cursor.spillChunk(data.allocator, data.config, chunk, needed) catch |err| return self.failStream(err);
                                    if (!spilled) return self.finish(.{ .value = .{null} });
                                    continue;
                                },
                            }
                            const size = cursor.nextReadSize(data.config, self.sender.storage) catch |err| {
                                if (err == error.MessageBufferTooSmall) return self.finish(.{ .err = err });
                                return self.failStream(err);
                            };
                            if (F == framing.ByteStream and cursor.input().len == 0) {
                                if (self.sender.storage) |storage| {
                                    // Direct zero-copy receive into caller-provided buffer.
                                    self.direct_output = true;
                                    self.target = storage[0..@min(storage.len, size)];
                                } else {
                                    self.direct_output = false;
                                    self.target = cursor.readSpace(data.allocator, size) catch |err| return self.finish(.{ .err = err });
                                }
                            } else {
                                if (F == framing.ByteStream) self.direct_output = false;
                                self.target = cursor.readSpace(data.allocator, size) catch |err| return self.finish(.{ .err = err });
                            }
                            const ctx = slot.context();
                            if (comptime has_tls) if (data.session) |*session| {
                                self.child = .{ .secure = undefined };
                                core.connectChild(&self.child.secure, tls.drive(ctx, session, .{ .read = self.target }), self);
                                self.child.secure.start();
                                return;
                            };
                            self.child = .{ .recv = undefined };
                            core.connectChild(&self.child.recv, io.recv(ctx, slot.fd(), self.target, 0), self);
                            self.child.recv.start();
                            return;
                        }
                    }
                    fn datagram(self: *Op, ctx: C, fd: i32) void {
                        if (comptime stream) unreachable;
                        if (self.sender.options.partial) return self.finish(.{ .err = error.PartialDatagramUnsupported });
                        const data = &self.sender.owner.slot.data;
                        if (data.pending_datagram) |retained| {
                            var frame = retained;
                            if (self.sender.storage) |storage| {
                                const count = @min(storage.len, retained.payload.len);
                                @memcpy(storage[0..count], retained.payload[0..count]);
                                frame.payload = storage[0..count];
                                frame.context.truncated = retained.context.truncated or count != retained.payload.len;
                                data.pending_datagram = null;
                            }
                            return self.finish(.{ .value = .{frame} });
                        }
                        self.target = if (self.sender.storage) |storage| storage[0..@min(storage.len, data.config.max_message_bytes)] else blk: {
                            data.receive.resize(data.allocator, data.config.max_message_bytes) catch |err| return self.finish(.{ .err = err });
                            break :blk data.receive.items;
                        };
                        self.iovec = .{ .base = self.target.ptr, .len = self.target.len };
                        self.header = .{ .name = self.address.ptr(), .namelen = self.address.len, .iov = @ptrCast(&self.iovec), .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
                        self.child = .{ .datagram = undefined };
                        core.connectChild(&self.child.datagram, io.recvmsg(ctx, fd, &self.header), self);
                        self.child.datagram.start();
                    }
                    pub fn setValue(self: *Op, values: *const Count) void {
                        const count = values[0];
                        if (stream) {
                            const cursor = &self.sender.owner.slot.data.receive;
                            if (F == framing.ByteStream and self.direct_output) {
                                if (count == 0) {
                                    cursor.eof = true;
                                    return self.finish(.{ .value = .{null} });
                                }
                                const frame: Frame = .{ .payload = self.target[0..count], .context = .{ .end_of_message = false } };
                                cursor.advanceFrame(true);
                                return self.finish(.{ .value = .{frame} });
                            }
                            cursor.eof = count == 0;
                            cursor.buffer.items.len += count;
                            return self.next();
                        }
                        self.address.len = self.header.namelen;
                        const peer = if (self.address.len == 0) null else Address.decode(&self.address) catch |err| return self.finish(.{ .err = err });
                        const frame: Frame = .{ .payload = self.target[0..@min(count, self.target.len)], .context = .{ .peer = peer, .truncated = self.header.flags & linux.MSG.TRUNC != 0 } };
                        if (self.sender.storage == null) self.sender.owner.slot.data.pending_datagram = frame;
                        self.finish(.{ .value = .{frame} });
                    }
                    fn failStream(self: *Op, err: anyerror) void {
                        const slot = &self.sender.owner.slot;
                        slot.data.poison(slot.fd());
                        self.finish(.{ .err = err });
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        if (stream) self.failStream(err) else self.finish(.{ .err = err });
                    }
                    pub fn setStopped(self: *Op) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: *Op, completion: core.Completion(Frames)) void {
                        if (self.acquired) self.sender.owner.slot.data.reader.store(false, .release);
                        if (completion == .value) {
                            self.result = completion.value;
                            return self.receiver.setValue(&self.result);
                        }
                        self.receiver.complete(&completion);
                    }
                };
            }
            pub fn connectInto(self: Read, out: anytype, receiver: anytype) void {
                out.* = .{ .sender = self, .receiver = .init(receiver) };
            }
        };
    };
}
