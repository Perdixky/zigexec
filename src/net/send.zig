//! Network connection encoding, write scheduling, and half-close operations.
const std = @import("std");
const contract = @import("protocol.zig");
const IoUring = @import("../backends/io_uring/context.zig");
const stopRequested = @import("../io/resource.zig").stopRequested;
const io = @import("../io/root.zig");
const completions = @import("../protocol/completion.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const receivers = @import("../execution/receiver.zig");
const message = @import("message.zig");
const framing = @import("framing.zig");
const tls = @import("tls.zig");
const Address = @import("endpoint.zig").Address;
const linux = std.os.linux;
const Empty = @Tuple(&.{});
const Count = @Tuple(&.{usize});

// Header (up to 8 bytes for length-prefixed framing) + typical small payload coalescing for TLS writes.
pub const tls_coalesce_capacity = 4096 + 8;

pub const Outbound = struct { id: u64, remaining: usize };

pub fn Operations(comptime Owner: type, comptime C: type, comptime F: type) type {
    const stream = contract.isStream(F);
    const has_tls = stream and tls.available();
    const custom_encoder = contract.hasCustomEncoder(F);
    const Outgoing = contract.Outgoing(F);

    return struct {
        pub const ShutdownWriteOp = if (!stream) void else struct {
            owner: *Owner,
            pub const Values = Empty;

            pub fn Operation(comptime R: type) type {
                return struct {
                    owner: *Owner,
                    receiver: receivers.Receiver(Empty, R),
                    submitted: bool = false,
                    child: union {
                        secure: if (has_tls) operation_contract.ChildOf(tls.Drive(C), TlsReceiver) else void,
                        shutdown: operation_contract.ChildOf(io.Shutdown(C), *Op),
                    } = undefined,
                    const Op = @This();

                    pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn reset(self: *Op) void {
                        self.submitted = false;
                    }

                    pub fn start(self: *Op) void {
                        const slot = &self.owner.slot;
                        const data = &slot.data;
                        if (data.writer.swap(true, .acq_rel)) return self.receiver.setValue(error.ResourceBusy);
                        if (stopRequested(self.getEnv())) return self.finish(.stopped);
                        if (data.terminal.load(.acquire)) return self.finish(.{ .err = error.ConnectionTerminated });
                        if (data.write_closed) return self.finish(.{ .err = error.WriteClosed });
                        if (data.outbound != null) return self.finish(.{ .err = error.IncompleteMessage });
                        if (comptime has_tls) if (data.session) |*session| {
                            self.submitted = true;
                            self.child = .{ .secure = undefined };
                            receivers.connectChild(&self.child.secure, tls.drive(slot.context(), session, .shutdown), TlsReceiver{ .op = self });
                            self.child.secure.start();
                            return;
                        };
                        self.shutdownSocket();
                    }
                    fn shutdownSocket(self: *Op) void {
                        const slot = &self.owner.slot;
                        self.child = .{ .shutdown = undefined };
                        receivers.connectChild(&self.child.shutdown, io.shutdown(slot.context(), slot.fd(), linux.SHUT.WR), self);
                        self.child.shutdown.start();
                    }
                    const TlsReceiver = struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) receiver_contract.EnvOf(R) {
                            return self.op.getEnv();
                        }
                        pub fn setValue(self: @This(), result: anyerror!Count) void {
                            _ = result catch |err| return self.op.finish(.{ .err = err });
                            self.op.shutdownSocket();
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.finish(.stopped);
                        }
                    };
                    pub fn setValue(self: *Op, result: anyerror!Empty) void {
                        _ = result catch |err| return self.finish(.{ .err = err });
                        self.owner.slot.data.write_closed = true;
                        self.finish(.{ .value = .{} });
                    }
                    pub fn setStopped(self: *Op) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: *Op, completion: completions.Completion(Empty)) void {
                        const slot = &self.owner.slot;
                        if (completion != .value and self.submitted) slot.data.poison(slot.fd());
                        slot.data.writer.store(false, .release);
                        self.receiver.complete(completion);
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .owner = self.owner, .receiver = .init(receiver) };
            }
        };

        pub const Write = struct {
            const compact_context = stream and !custom_encoder;
            const needs_scatter = !stream or F != framing.ByteStream;
            const CompactContext = struct {
                message_id: ?u64 = null,
                total_bytes: ?usize = null,
                end_of_message: bool = true,
                invalid: bool = false,
            };
            const StoredContext = if (compact_context) CompactContext else message.Context;

            owner: *Owner,
            payload: Outgoing = undefined,
            message_context: StoredContext = .{},
            pub const Values = Empty;

            pub fn packContext(ctx: message.Context) StoredContext {
                if (comptime !compact_context) return ctx;
                return .{
                    .message_id = ctx.message_id,
                    .total_bytes = ctx.total_bytes,
                    .end_of_message = ctx.end_of_message,
                    .invalid = ctx.peer != null or ctx.truncated,
                };
            }

            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: Write,
                    receiver: receivers.Receiver(Empty, R),
                    encoded: if (stream and F != framing.ByteStream) framing.Encoded else void = if (stream and F != framing.ByteStream) .{} else {},
                    outbound: if (stream and F != framing.ByteStream) ?Outbound else void = if (stream and F != framing.ByteStream) null else {},
                    encoded_payload: if (custom_encoder) []const u8 else void = if (custom_encoder) "" else {},
                    buffer: []const u8 = "",
                    sending_prefix: bool = true,
                    submitted: bool = false,
                    address: if (!stream) Address.SockAddr else void = undefined,
                    iovecs: if (needs_scatter) [2]std.posix.iovec_const else void = undefined,
                    header: if (needs_scatter) linux.msghdr_const else void = undefined,
                    child: if (!stream) union {
                        message: operation_contract.ChildOf(io.SendMsg(C), *Op),
                    } else if (F == framing.ByteStream) union {
                        send: operation_contract.ChildOf(io.Send(C), *Op),
                        secure: if (has_tls) operation_contract.ChildOf(tls.Drive(C), *Op) else void,
                    } else union {
                        send: operation_contract.ChildOf(io.Send(C), *Op),
                        secure: if (has_tls) operation_contract.ChildOf(tls.Drive(C), *Op) else void,
                        message: operation_contract.ChildOf(io.SendMsg(C), *Op),
                    } = undefined,
                    const Op = @This();
                    pub fn ioReactor(self: *const Op) ?*IoUring {
                        return self.sender.owner.ioReactor();
                    }
                    pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn reset(self: *Op) void {
                        self.sending_prefix = true;
                        self.submitted = false;
                        if (comptime stream and F != framing.ByteStream) {
                            self.encoded = .{};
                            self.outbound = null;
                        }
                    }

                    pub fn start(self: *Op) void {
                        const s = self.sender;
                        const data = &s.owner.slot.data;
                        if (data.writer.swap(true, .acq_rel)) return self.receiver.setValue(error.ResourceBusy);
                        if (stopRequested(self.getEnv())) return self.finish(.stopped);
                        if (data.terminal.load(.acquire)) return self.finish(.{ .err = error.ConnectionTerminated });
                        if (comptime !stream) return self.datagram();
                        if (data.write_closed) return self.finish(.{ .err = error.WriteClosed });
                        if (comptime compact_context) {
                            if (s.message_context.invalid) return self.finish(.{ .err = error.InvalidMessageContext });
                        } else {
                            if (s.message_context.peer != null or s.message_context.truncated) return self.finish(.{ .err = error.InvalidMessageContext });
                        }
                        self.prepareFrame(data) catch |err| return self.finish(.{ .err = err });
                        self.buffer = if (comptime F == framing.ByteStream) "" else self.encoded.bytes();
                        self.sendNext();
                    }
                    fn prepareFrame(self: *Op, data: anytype) !void {
                        const s = self.sender;
                        const meta = s.message_context;
                        if (comptime F == framing.ByteStream) {
                            if (meta.message_id != null) return error.PartialSendUnsupported;
                            if (!meta.end_of_message or meta.total_bytes != null) return error.InvalidMessageContext;
                            return;
                        }
                        if (custom_encoder) {
                            if (meta.message_id != null or !meta.end_of_message or meta.total_bytes != null) return error.PartialSendUnsupported;
                            const encoded: framing.EncodedMessage = try data.config.encodeMessage(&self.sender.payload, meta);
                            self.encoded = encoded.header;
                            self.encoded_payload = encoded.payload;
                            return;
                        }
                        if (data.outbound) |pending| {
                            if (meta.message_id != pending.id) return error.ResourceBusy;
                            if (meta.total_bytes != null or s.payload.len > pending.remaining) return error.InvalidMessageLength;
                            self.outbound = .{ .id = pending.id, .remaining = pending.remaining - s.payload.len };
                        } else if (meta.message_id) |id| {
                            const total = meta.total_bytes orelse return error.MissingMessageLength;
                            if (s.payload.len > total) return error.InvalidMessageLength;
                            self.encoded = try data.config.encode(total);
                            self.outbound = .{ .id = id, .remaining = total - s.payload.len };
                        } else {
                            if (!meta.end_of_message or meta.total_bytes != null) return error.InvalidMessageContext;
                            self.encoded = try data.config.encode(s.payload.len);
                        }
                        if (self.outbound) |pending| {
                            if ((pending.remaining == 0) != meta.end_of_message) return error.InvalidMessageLength;
                            if (meta.end_of_message) self.outbound = null;
                        }
                    }
                    fn body(self: *Op) []const u8 {
                        return if (custom_encoder) self.encoded_payload else self.sender.payload;
                    }
                    fn sendNext(self: *Op) void {
                        if (comptime !stream) unreachable;
                        if (self.buffer.len == 0 and self.sending_prefix) {
                            self.sending_prefix = false;
                            self.buffer = self.body();
                        }
                        if (self.buffer.len == 0) {
                            if (comptime F != framing.ByteStream) self.sender.owner.slot.data.outbound = self.outbound;
                            return self.finish(.{ .value = .{} });
                        }
                        if (stopRequested(self.getEnv())) return self.setStopped();
                        const slot = &self.sender.owner.slot;
                        const ctx = slot.context();
                        self.submitted = true;
                        if (comptime has_tls) if (slot.data.session) |*session| {
                            self.child = .{ .secure = undefined };
                            var write_slice = self.buffer;
                            if (comptime F != framing.ByteStream) {
                                if (self.sending_prefix and self.body().len != 0) {
                                    const payload = self.body();
                                    const combined_len = self.buffer.len + payload.len;
                                    if (combined_len <= tls_coalesce_capacity) {
                                        if (slot.data.coalesceBuffer()) |scratch| {
                                            @memcpy(scratch[0..self.buffer.len], self.buffer);
                                            @memcpy(scratch[self.buffer.len..combined_len], payload);
                                            write_slice = scratch[0..combined_len];
                                        }
                                    }
                                }
                            }
                            receivers.connectChild(&self.child.secure, tls.drive(ctx, session, .{ .write = write_slice }), self);
                            self.child.secure.start();
                            return;
                        };
                        if (comptime needs_scatter) {
                            if (self.sending_prefix and self.body().len != 0) {
                                // Submit header and payload together. Retry from the exact byte
                                // where a short send stopped, including a split inside the prefix.
                                const payload = self.body();
                                self.iovecs = .{
                                    .{ .base = self.buffer.ptr, .len = self.buffer.len },
                                    .{ .base = payload.ptr, .len = payload.len },
                                };
                                return self.sendMessage(null, 2);
                            }
                        }
                        self.child = .{ .send = undefined };
                        receivers.connectChild(&self.child.send, slot.send(self.buffer), self);
                        self.child.send.start();
                    }
                    fn datagram(self: *Op) void {
                        if (comptime stream) unreachable;
                        const s = self.sender;
                        const data = &s.owner.slot.data;
                        const meta = s.message_context;
                        if (meta.message_id != null or !meta.end_of_message or meta.total_bytes != null or meta.truncated)
                            return self.finish(.{ .err = error.PartialDatagramUnsupported });
                        if (s.payload.len > data.config.max_message_bytes) return self.finish(.{ .err = error.MessageTooBig });
                        if (!data.connected and meta.peer == null) return self.finish(.{ .err = error.MissingPeer });
                        if (meta.peer) |peer| self.address = peer.encode() catch |err| return self.finish(.{ .err = err });
                        self.iovecs[0] = .{ .base = s.payload.ptr, .len = s.payload.len };
                        self.sendMessage(if (meta.peer != null) &self.address else null, 1);
                    }
                    fn sendMessage(self: *Op, peer: ?*Address.SockAddr, vectors: usize) void {
                        if (comptime !needs_scatter) unreachable;
                        const slot = &self.sender.owner.slot;
                        self.header = .{
                            .name = if (peer) |address| address.ptr() else null,
                            .namelen = if (peer) |address| address.len else 0,
                            .iov = @ptrCast(&self.iovecs),
                            .iovlen = vectors,
                            .control = null,
                            .controllen = 0,
                            .flags = 0,
                        };
                        self.child = .{ .message = undefined };
                        receivers.connectChild(&self.child.message, io.sendmsg(slot.context(), slot.fd(), &self.header), self);
                        self.child.message.start();
                    }
                    pub fn setValue(self: *Op, result: anyerror!Count) void {
                        const values = result catch |err| return self.finish(.{ .err = err });
                        if (!stream) return self.finish(if (values[0] == self.sender.payload.len) .{ .value = .{} } else .{ .err = error.ShortDatagramWrite });
                        if (values[0] == 0) return self.finish(.{ .err = error.ShortStreamWrite });
                        const count = values[0];
                        if (self.sending_prefix and count > self.buffer.len) {
                            self.sending_prefix = false;
                            self.buffer = self.body()[count - self.buffer.len ..];
                        } else self.buffer = self.buffer[count..];
                        self.sendNext();
                    }
                    pub fn setStopped(self: *Op) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: *Op, completion: completions.Completion(Empty)) void {
                        const slot = &self.sender.owner.slot;
                        if (stream and completion != .value and self.submitted) slot.data.poison(slot.fd());
                        slot.data.writer.store(false, .release);
                        self.receiver.complete(completion);
                    }
                };
            }
            pub fn connectInto(self: Write, out: anytype, receiver: anytype) void {
                out.* = .{ .sender = self, .receiver = .init(receiver) };
            }
        };
    };
}
