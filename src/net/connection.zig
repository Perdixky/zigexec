//! Connection owner, shared state, and transport-specialized capability views.
//! Framing/decoding lives in `frame_cursor.zig`, receive scheduling in
//! `receive.zig`, and encoding/write scheduling in `send.zig`.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const types = @import("../types.zig");
const immediate = @import("../senders/immediate.zig");
const pipeline_source = @import("../pipeline/source.zig");
const IoUring = @import("../backends/io_uring/context.zig");
const resource = @import("../io/resource.zig");
const message = @import("message.zig");
const framing = @import("framing.zig");
const tls = @import("tls.zig");
const owner = @import("owner.zig");
const frame_cursor = @import("frame_cursor.zig");
const receive_ops = @import("receive.zig");
const send_ops = @import("send.zig");
const linux = std.os.linux;
const FromPull = pipeline_source.FromPull;
const Guarded = pipeline_source.Guarded;
const Address = @import("endpoint.zig").Address;

const tls_coalesce_capacity = send_ops.tls_coalesce_capacity;

pub fn Connection(comptime C: type, comptime F: type) type {
    const stream = F.transport == .reliable_stream;
    const has_tls = stream and tls.available();
    const has_pool = stream and C == *IoUring;
    const custom_encoder = stream and @hasDecl(F, "encodeMessage");
    return struct {
        slot: Owner = .{},
        const Self = @This();
        pub const Outgoing = if (custom_encoder) F.Outgoing else []const u8;
        pub const Frame = message.Message(F.Metadata);
        pub const Received = message.Received(F.Metadata);
        const Owner = owner.Slot(C, Data);
        pub const Close = Owner.Close;

        const Rx = receive_ops.Operations(Self, C, F);
        const Tx = send_ops.Operations(Self, C, F);

        pub const Data = struct {
            config: F,
            allocator: std.mem.Allocator,
            session: if (has_tls) ?tls.Session else void = if (has_tls) null else {},
            coalesce: if (has_tls and F != framing.ByteStream) ?*[tls_coalesce_capacity]u8 else void = if (has_tls and F != framing.ByteStream) null else {},
            reader: std.atomic.Value(bool) = .init(false),
            writer: std.atomic.Value(bool) = .init(false),
            terminal: std.atomic.Value(bool) = .init(false),
            write_closed: if (stream) bool else void = if (stream) false else {},
            outbound: if (stream) ?send_ops.Outbound else void = if (stream) null else {},
            receive: if (stream) frame_cursor.FrameCursor(F) else std.ArrayList(u8) = if (stream) .{} else .empty,
            connected: bool,
            pending_datagram: if (stream) void else ?Frame = if (stream) {} else null,
            pool: if (has_pool) ?*IoUring.ProvidedBufferPool else void = if (has_pool) null else {},

            pub fn hasSession(self: *const Data) bool {
                return if (comptime has_tls) self.session != null else false;
            }
            pub fn coalesceBuffer(self: *Data) ?*[tls_coalesce_capacity]u8 {
                if (comptime !(has_tls and F != framing.ByteStream)) return null;
                if (self.coalesce) |buf| return buf;
                const buf = self.allocator.create([tls_coalesce_capacity]u8) catch return null;
                self.coalesce = buf;
                return buf;
            }
            pub fn poison(self: *Data, fd: i32) void {
                if (!self.terminal.swap(true, .acq_rel)) _ = linux.shutdown(fd, linux.SHUT.RDWR);
            }
            pub fn deinit(self: *Data) void {
                if (comptime has_tls) if (self.session) |*session| session.deinit();
                if (comptime has_tls and F != framing.ByteStream) {
                    if (self.coalesce) |buf| {
                        self.allocator.destroy(buf);
                        self.coalesce = null;
                    }
                }
                self.receive.deinit(self.allocator);
            }
        };

        /// Adopt an already-connected socket descriptor into this owner.
        /// Validates the framer configuration before reserving the slot; on
        /// error the descriptor remains owned by the caller.
        pub fn adopt(self: *Self, ctx: C, fd: i32, config: F, allocator: std.mem.Allocator) !void {
            try config.validate();
            try self.slot.reserve();
            self.slot.publish(ctx, fd, .{
                .config = config,
                .allocator = allocator,
                .session = if (comptime has_tls) null else {},
                .connected = true,
            });
        }
        /// Optional performance hint requesting an io_uring provided buffer pool
        /// for plaintext stream receives. Silently ignored for non-io_uring
        /// backends, datagram transports, and TLS sessions.
        pub fn preferReceivePool(self: *Self, pool: ?*IoUring.ProvidedBufferPool) void {
            if (comptime has_pool) self.slot.data.pool = pool;
        }
        /// Compatibility alias for `preferReceivePool`.
        pub const setReceivePool = preferReceivePool;

        pub fn close(self: *Self) Close {
            return self.slot.close();
        }
        pub fn view(self: *Self) View {
            return .{ .owner = self };
        }
        pub fn localEndpoint(self: *Self) !Address {
            return self.slot.localEndpoint();
        }

        pub const View = if (F == framing.ByteStream) BytesView else if (stream) StreamView else DatagramView;
        const CommonView = struct {
            owner: *Self,
            const V = View;
            pub const ConnectionOwner = Self;
            pub const Receive = Protected(fluent.Sender(Rx.ReceiveInto));
            pub const Messages = Guarded(if (has_pool) Rx.Source else FromPull(Rx.Producer));
            pub const MessagesOwned = message.OwnedSource(Messages, F.Metadata);
            pub const MessageSink = struct {
                view: V,
                pub fn push(self: *const @This(), output: if (stream) Outgoing else Frame) Send {
                    return if (stream) self.view.send(output, .{}) else self.view.send(output.payload, output.context);
                }
                pub fn finish(_: *const @This()) types.Just(.{}) {
                    return fluent.asSender(immediate.just(.{}));
                }
            };
            pub const Send = Protected(fluent.Sender(Tx.Write));
            pub const ShutdownWrite = if (stream) Protected(fluent.Sender(Tx.ShutdownWriteOp)) else void;
            pub const Message = Frame;
            pub const Received = Self.Received;

            pub fn localEndpoint(self: V) !Address {
                return self.owner.localEndpoint();
            }
            pub fn remoteEndpoint(self: V) !Address {
                return self.owner.slot.peerEndpoint();
            }
            pub fn receive(self: V, storage: []u8, options: message.ReceiveOptions) Receive {
                return resource.guard(self.owner.slot.control(), fluent.asSender(Rx.ReceiveInto{ .owner = self.owner, .storage = storage, .options = options }));
            }
            pub fn messages(self: V, options: message.ReceiveOptions) Messages {
                return .{ .control = self.owner.slot.control(), .source = if (has_pool) .{ .owner = self.owner, .options = options } else .{ .producer = .{ .owner = self.owner, .options = options } } };
            }
            pub fn messagesOwned(self: V, options: message.ReceiveOptions) MessagesOwned {
                return .{ .source = self.messages(options), .backing = .{ .allocator = &self.owner.slot.data.allocator } };
            }
            pub fn messagesOwnedWithPool(self: V, options: message.ReceiveOptions, pool: *message.BufferPool) MessagesOwned {
                return .{ .source = self.messages(options), .backing = .{ .pool = pool } };
            }
            pub fn messageSink(self: V) MessageSink {
                return .{ .view = self };
            }
            pub fn send(self: V, payload: Outgoing, ctx: message.Context) Send {
                return resource.guard(self.owner.slot.control(), fluent.asSender(Tx.Write{
                    .owner = self.owner,
                    .payload = payload,
                    .message_context = Tx.Write.packContext(ctx),
                }));
            }
        };

        const StreamView = struct {
            pub const borrowed_result = true;
            owner: *Self,
            pub const ConnectionOwner = Self;
            pub const Message = Frame;
            pub const Received = Self.Received;
            pub const Send = CommonView.Send;
            pub const Receive = CommonView.Receive;
            pub const Messages = CommonView.Messages;
            pub const MessagesOwned = CommonView.MessagesOwned;
            pub const OwnedMessage = message.OwnedMessage(F.Metadata);
            pub const MessageSink = CommonView.MessageSink;
            pub const ShutdownWrite = CommonView.ShutdownWrite;
            pub const send = CommonView.send;
            pub const receive = CommonView.receive;
            pub const messages = CommonView.messages;
            pub const messagesOwned = CommonView.messagesOwned;
            pub const messagesOwnedWithPool = CommonView.messagesOwnedWithPool;
            pub const messageSink = CommonView.messageSink;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
            pub fn shutdownWrite(self: View) ShutdownWrite {
                return resource.guard(self.owner.slot.control(), fluent.asSender(Tx.ShutdownWriteOp{ .owner = self.owner }));
            }
        };

        const BytesView = struct {
            pub const borrowed_result = true;
            owner: *Self,
            pub const ConnectionOwner = Self;
            pub const Message = Frame;
            pub const Received = Self.Received;
            pub const Send = CommonView.Send;
            pub const Receive = CommonView.Receive;
            pub const Messages = CommonView.Messages;
            pub const MessagesOwned = CommonView.MessagesOwned;
            pub const OwnedMessage = message.OwnedMessage(F.Metadata);
            pub const MessageSink = CommonView.MessageSink;
            pub const ShutdownWrite = CommonView.ShutdownWrite;
            pub const send = CommonView.send;
            pub const receive = CommonView.receive;
            pub const messages = CommonView.messages;
            pub const messagesOwned = CommonView.messagesOwned;
            pub const messagesOwnedWithPool = CommonView.messagesOwnedWithPool;
            pub const messageSink = CommonView.messageSink;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
            pub const shutdownWrite = StreamView.shutdownWrite;

            pub const Reader = struct {
                view: BytesView,
                pub const ReadSome = Protected(fluent.Sender(Rx.ReadBytes));
                pub fn readSome(self: Reader, bytes: []u8) ReadSome {
                    return resource.guard(self.view.owner.slot.control(), fluent.asSender(Rx.ReadBytes{ .owner = self.view.owner, .buffer = bytes }));
                }
            };
            pub const Writer = struct {
                view: BytesView,
                const CountSent = struct {
                    count: usize,
                    pub fn call(self: @This()) usize {
                        return self.count;
                    }
                };
                pub const WriteAll = Send.Then(CountSent, .{});
                pub fn writeAll(self: Writer, bytes: []const u8) WriteAll {
                    return self.view.send(bytes, .{}).then(CountSent, .{bytes.len});
                }
            };
            pub fn reader(self: BytesView) Reader {
                return .{ .view = self };
            }
            pub fn writer(self: BytesView) Writer {
                return .{ .view = self };
            }
        };

        const DatagramView = struct {
            pub const borrowed_result = true;
            owner: *Self,
            pub const ConnectionOwner = Self;
            pub const Message = Frame;
            pub const Received = Self.Received;
            pub const Send = CommonView.Send;
            pub const Receive = CommonView.Receive;
            pub const Messages = CommonView.Messages;
            pub const MessagesOwned = CommonView.MessagesOwned;
            pub const OwnedMessage = message.OwnedMessage(F.Metadata);
            pub const MessageSink = CommonView.MessageSink;
            pub const send = CommonView.send;
            pub const receive = CommonView.receive;
            pub const messages = CommonView.messages;
            pub const messagesOwned = CommonView.messagesOwned;
            pub const messagesOwnedWithPool = CommonView.messagesOwnedWithPool;
            pub const messageSink = CommonView.messageSink;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
        };

        fn Protected(comptime S: type) type {
            return fluent.Sender(resource.Guard(S));
        }
    };
}

/// Package-internal slot helpers for Preconnection and Listener.
pub fn reserveSlot(conn: anytype) !void {
    return conn.slot.reserve();
}
pub fn abandonSlot(conn: anytype) void {
    conn.slot.abandon();
}
pub fn installSlot(conn: anytype, ctx: anytype, fd: i32, config: anytype, allocator: std.mem.Allocator, session: ?tls.Session, connected: bool) void {
    const has_session = @typeInfo(@TypeOf(conn.slot.data.session)) != .void;
    conn.slot.publish(ctx, fd, .{
        .config = config,
        .allocator = allocator,
        .session = if (comptime has_session) session else {},
        .connected = connected,
    });
}
