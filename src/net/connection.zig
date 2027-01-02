//! Connection owner, shared state, and transport-specialized capability views.
//! Framing/decoding lives in `frame_cursor.zig`, receive scheduling in
//! `receive.zig`, and encoding/write scheduling in `send.zig`.
const std = @import("std");
const contract = @import("protocol.zig");
const fluent = @import("../execution/sender.zig");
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
const Address = @import("endpoint.zig").Address;

const tls_coalesce_capacity = send_ops.tls_coalesce_capacity;

pub fn Connection(comptime C: type, comptime F: type) type {
    const stream = contract.isStream(F);
    const has_tls = stream and tls.available();
    const has_pool = stream and C == *IoUring;
    return struct {
        slot: Owner = .{},
        const Self = @This();
        pub const Outgoing = contract.Outgoing(F);
        pub const Frame = message.Message(contract.Metadata(F));
        pub const Received = message.Received(contract.Metadata(F));
        pub const OwnedReceive = message.OwnedReceive(contract.Metadata(F));
        const Owner = owner.Slot(C, Data);
        pub const Close = Owner.Close;

        const Rx = receive_ops.Operations(Self, C, F);
        const ReceiveOp = @import("receive_borrowed.zig").Receive(Self, Rx, has_pool);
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
            pool: if (has_pool) ?*IoUring.ProvidedBufferPool else void = if (has_pool) null else {},
            receive_failure: ?anyerror = null,

            pub fn canRegister(self: *const Data) bool {
                return F == framing.ByteStream and !self.hasSession();
            }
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
            if (comptime has_pool) {
                if (pool) |p| p.pinned.bindOrAssertUnchanged();
                self.slot.data.pool = pool;
            }
        }
        /// Compatibility alias for `preferReceivePool`.
        pub const setReceivePool = preferReceivePool;

        /// Only a plain transport can route both stop tokens directly to
        /// the reactor. TLS may wait on other operations between I/O calls.
        pub fn ioReactor(self: *const Self) ?*IoUring {
            if (comptime C != *IoUring) return null;
            const ctx = self.slot.context();
            return if (!self.slot.data.hasSession() and ctx.isReactorThread()) ctx else null;
        }

        pub fn discard(self: *Self) void {
            self.slot.discard();
        }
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
            pub const Receive = fluent.Sender(ReceiveOp);
            pub const ReceiveInto = Protected(fluent.Sender(Rx.ReceiveInto));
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
            /// Transfer one frame with its backing storage to the receiver.
            pub fn receive(self: V, options: message.ReceiveOptions) Receive {
                return fluent.asSender(ReceiveOp{ .owner = self.owner, .options = options });
            }
            /// Use caller-owned storage so the result can outlive the operation.
            pub fn receiveInto(self: V, storage: []u8, options: message.ReceiveOptions) ReceiveInto {
                return resource.guard(self.owner.slot.control(), fluent.asSender(Rx.ReceiveInto{ .owner = self.owner, .storage = storage, .options = options }));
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
            owner: *Self,
            pub const ConnectionOwner = Self;
            pub const Message = Frame;
            pub const Received = Self.Received;
            pub const Send = CommonView.Send;
            pub const Receive = CommonView.Receive;
            pub const ReceiveInto = CommonView.ReceiveInto;
            pub const OwnedReceive = Self.OwnedReceive;
            pub const receiveInto = CommonView.receiveInto;
            pub const OwnedMessage = message.OwnedMessage(contract.Metadata(F));
            pub const ShutdownWrite = CommonView.ShutdownWrite;
            pub const send = CommonView.send;
            pub const receive = CommonView.receive;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
            pub fn shutdownWrite(self: View) ShutdownWrite {
                return resource.guard(self.owner.slot.control(), fluent.asSender(Tx.ShutdownWriteOp{ .owner = self.owner }));
            }
        };

        const BytesView = struct {
            owner: *Self,
            pub const ConnectionOwner = Self;
            pub const Message = Frame;
            pub const Received = Self.Received;
            pub const Send = CommonView.Send;
            pub const Receive = CommonView.Receive;
            pub const ReceiveInto = CommonView.ReceiveInto;
            pub const OwnedReceive = Self.OwnedReceive;
            pub const receiveInto = CommonView.receiveInto;
            pub const OwnedMessage = message.OwnedMessage(contract.Metadata(F));
            pub const ShutdownWrite = CommonView.ShutdownWrite;
            pub const send = CommonView.send;
            pub const receive = CommonView.receive;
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
            owner: *Self,
            pub const ConnectionOwner = Self;
            pub const Message = Frame;
            pub const Received = Self.Received;
            pub const Send = CommonView.Send;
            pub const Receive = CommonView.Receive;
            pub const ReceiveInto = CommonView.ReceiveInto;
            pub const OwnedReceive = Self.OwnedReceive;
            pub const receiveInto = CommonView.receiveInto;
            pub const OwnedMessage = message.OwnedMessage(contract.Metadata(F));
            pub const send = CommonView.send;
            pub const receive = CommonView.receive;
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
