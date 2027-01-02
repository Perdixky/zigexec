//! Stream and datagram listeners, separated from Preconnection dialing logic.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const IoUring = @import("../backends/io_uring/context.zig");
const io = @import("../io/root.zig");
const time = @import("../time/root.zig");
const completions = @import("../protocol/completion.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const resource = @import("../io/resource.zig");
const os = @import("../os/linux.zig");
const connection = @import("connection.zig");
const message = @import("message.zig");
const tls = @import("tls.zig");
const owner = @import("owner.zig");
const Address = @import("endpoint.zig").Address;
const linux = std.os.linux;
const Empty = @Tuple(&.{});

pub fn setNonblocking(fd: i32) !void {
    const old = try os.checked(linux.fcntl(fd, linux.F.GETFL, 0));
    const flag: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = try os.checked(linux.fcntl(fd, linux.F.SETFL, old | flag));
}

pub fn StreamListener(comptime C: type, comptime F: type) type {
    const Connection = connection.Connection(C, F);
    const has_tls = tls.available();
    const has_pool = C == *IoUring;
    return struct {
        slot: Slot = .{},
        const Self = @This();
        const Slot = owner.Slot(C, Data);
        const Data = struct {
            framer: F,
            secure: if (has_tls) ?tls.Context else void = if (has_tls) null else {},
            timeout_ns: ?u64,
            pub fn canRegister(_: *const @This()) bool {
                return true;
            }
            pub fn deinit(self: *@This()) void {
                if (comptime has_tls) if (self.secure) |*secure| secure.deinit();
            }
        };

        /// Accepted socket and listener configuration transferred by value to a
        /// session task. Independent of the listener's lifetime.
        pub const Pending = struct {
            guard: @import("../detail/move_guard.zig").MoveGuard = .init(.live),
            context: C,
            fd: i32,
            framer: F,
            secure: if (has_tls) ?tls.Context else void = if (has_tls) null else {},
            timeout_ns: ?u64 = null,
            pool: if (has_pool) ?*IoUring.ProvidedBufferPool else void = if (has_pool) null else {},

            pub const Open = fluent.Sender(OpenPending(true));
            pub const OpenInto = fluent.Sender(OpenPending(false));

            /// Optional performance hint requesting an io_uring provided buffer
            /// pool for plaintext stream receives before `open()`. Ignored when
            /// unsupported or when TLS is enabled.
            pub fn preferReceivePool(self: *Pending, pool: ?*IoUring.ProvidedBufferPool) void {
                self.guard.assertEql(.live);
                if (comptime has_pool) {
                    if (pool) |p| p.pinned.bindOrAssertUnchanged();
                    self.pool = pool;
                }
            }
            /// Compatibility alias for `preferReceivePool`.
            pub const setReceivePool = preferReceivePool;

            pub fn move(self: *Pending) Pending {
                self.guard.assertEql(.live);
                const pending = self.*;
                self.guard.transition(.moved);
                self.fd = -1;
                if (has_tls) self.secure = null;
                return pending;
            }

            /// Close the accepted socket and release any retained TLS context if
            /// `open()` was never started (for example in `errdefer` on spawn failure).
            pub fn deinit(self: *Pending) void {
                if (comptime has_tls) {
                    if (self.secure) |*secure| secure.deinit();
                    self.secure = null;
                }
                if (self.fd >= 0) {
                    os.close(self.fd) catch {};
                    self.guard.transition(.released);
                }
                self.fd = -1;
            }

            /// Perform the handshake and transfer a stable connection handle.
            pub fn open(self: Pending) Open {
                self.guard.assertEql(.live);
                return fluent.asSender(OpenPending(true){ .pending = self, .output = {} });
            }

            /// Escape hatch: complete handshake and install into a caller-managed owner.
            pub fn openInto(self: Pending, output: *Connection) OpenInto {
                self.guard.assertEql(.live);
                return fluent.asSender(OpenPending(false){ .pending = self, .output = output });
            }
        };

        pub const Close = Slot.Close;
        pub fn localEndpoint(self: *Self) !Address {
            return self.slot.localEndpoint();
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

        pub const View = struct {
            owner: *Self,
            pub const ConnectionOwner = Connection;
            pub const ConnectionView = Connection.View;
            pub const Context = C;
            pub const Pending = Self.Pending;
            pub const AcceptPending = fluent.Sender(AcceptPendingImpl);
            pub const AcceptOwned = AcceptPending;
            pub const Accept = fluent.Sender(AcceptCombined(true));
            pub const AcceptInto = fluent.Sender(AcceptCombined(false));

            /// Transfer the accepted socket before performing a TLS handshake.
            pub fn acceptPending(self: @This()) AcceptPending {
                return .{ .inner = .{ .listener = self.owner } };
            }

            /// Transfer the accepted socket to the receiver before TLS handshake.
            pub fn acceptOwned(self: @This()) AcceptOwned {
                return .{ .inner = .{ .listener = self.owner } };
            }

            /// Accept, handshake and transfer a stable connection handle.
            pub fn accept(self: @This()) Accept {
                return fluent.asSender(AcceptCombined(true){ .listener = self.owner, .output = {} });
            }

            /// Escape hatch: accept and handshake into a caller-managed Connection owner.
            pub fn acceptInto(self: @This(), output: *Connection) AcceptInto {
                return fluent.asSender(AcceptCombined(false){ .listener = self.owner, .output = output });
            }

            pub fn localEndpoint(self: @This()) !Address {
                return self.owner.localEndpoint();
            }
            pub fn isTls(self: @This()) bool {
                return isTlsOwner(self.owner);
            }
            pub fn control(self: @This()) *resource.Control {
                return self.owner.slot.control();
            }
        };

        /// Runs `io.accept` while guarded by `listener.slot.control()` so retaining
        /// the TLS context from `listener.slot.data` cannot race with `listener.close()`.
        const AcceptRaw = struct {
            listener: *Self,
            pub const Values = @Tuple(&.{Pending});
            pub fn Operation(comptime R: type) type {
                return struct {
                    listener: *Self,
                    receiver: receivers.Receiver(Values, R),
                    child: operation_contract.ChildOf(io.Accept(C), *Op) = undefined,
                    const Op = @This();

                    pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        receivers.connectChild(&self.child, self.listener.slot.accept(), self);
                        self.child.start();
                    }
                    pub fn setValue(self: *Op, result: anyerror!io.Accept(C).Values) void {
                        const value = result catch |err| return self.receiver.setValue(err);
                        const fd = value[0];
                        if (self.getEnv().stop_token.stopRequested()) {
                            os.close(fd) catch {};
                            return self.receiver.setStopped();
                        }
                        const slot = &self.listener.slot;
                        self.receiver.setValue(Values{.{
                            .context = slot.context(),
                            .fd = fd,
                            .framer = slot.data.framer,
                            .secure = if (comptime has_tls) if (slot.data.secure) |secure| secure.retain() else null else {},
                            .timeout_ns = slot.data.timeout_ns,
                        }});
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            pub fn connectInto(self: AcceptRaw, out: anytype, receiver: anytype) void {
                out.* = .{ .listener = self.listener, .receiver = .init(receiver) };
            }
        };

        const GuardedAccept = fluent.Sender(resource.Guard(fluent.Sender(AcceptRaw)));

        const AcceptPendingImpl = struct {
            listener: *Self,
            pub const Values = @Tuple(&.{Pending});

            pub fn Operation(comptime R: type) type {
                return struct {
                    listener: *Self,
                    receiver: receivers.Receiver(Values, R),
                    child: operation_contract.ChildOf(GuardedAccept, *Op) = undefined,
                    const Op = @This();

                    pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        const guarded = resource.guard(self.listener.slot.control(), fluent.asSender(AcceptRaw{ .listener = self.listener }));
                        receivers.connectChild(&self.child, guarded, self);
                        self.child.start();
                    }
                    pub fn setValue(self: *Op, result: anyerror!AcceptRaw.Values) void {
                        const values = result catch |err| return self.receiver.setValue(err);
                        if (self.getEnv().stop_token.stopRequested()) {
                            var pending = values[0];
                            pending.deinit();
                            return self.receiver.setStopped();
                        }
                        self.receiver.setValue(values);
                    }
                    pub fn setStopped(self: *Op) void {
                        self.receiver.setStopped();
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .listener = self.listener, .receiver = .init(receiver) };
            }
        };

        fn OpenPending(comptime owned: bool) type {
            const ResultValues = if (owned) @Tuple(&.{resource.Handle(Connection, Connection.View)}) else Empty;
            return struct {
                pending: Pending,
                output: if (owned) void else *Connection,
                pub const Values = ResultValues;
                const Sender = @This();

                pub fn deinit(self: *Sender) void {
                    self.pending.deinit();
                }

                pub fn Operation(comptime R: type) type {
                    const Handshake = time.WithOptionalTimeout(C, tls.Drive(C));
                    return struct {
                        sender: Sender,
                        receiver: receivers.Receiver(ResultValues, R),
                        handshake_result: if (has_tls) completions.Completion(Empty) else void = undefined,
                        fd: i32 = -1,
                        secure: if (has_tls) ?tls.Context else void = if (has_tls) null else {},
                        session: if (has_tls) ?tls.Session else void = if (has_tls) null else {},
                        reserved: if (!owned) bool else void = if (!owned) false else {},
                        handshake: if (has_tls) operation_contract.ChildOf(Handshake, HandshakeReceiver) else void = undefined,
                        const Op = @This();

                        pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                            return self.receiver.getEnv();
                        }
                        pub fn start(self: *Op) void {
                            if (self.sender.pending.fd < 0) return self.receiver.setStopped();
                            self.fd = self.sender.pending.fd;
                            self.sender.pending.fd = -1;
                            if (comptime has_tls) {
                                self.secure = self.sender.pending.secure;
                                self.sender.pending.secure = null;
                            }
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            if (comptime !owned) {
                                connection.reserveSlot(self.sender.output) catch |err| return self.finish(.{ .err = err });
                                self.reserved = true;
                            }
                            if (comptime has_tls) {
                                if (self.secure) |secure| {
                                    setNonblocking(self.fd) catch |err| return self.finish(.{ .err = err });
                                    self.session = tls.Session.init(secure, self.fd, null, null) catch |err| return self.finish(.{ .err = err });
                                    const ctx = self.sender.pending.context;
                                    const handshake = tls.drive(ctx, &self.session.?, .handshake);
                                    receivers.connectChild(&self.handshake, time.withOptionalTimeout(ctx, handshake, self.sender.pending.timeout_ns), HandshakeReceiver{ .op = self });
                                    self.handshake.start();
                                    return;
                                }
                            }
                            self.promote();
                        }
                        pub fn deinit(self: *Op) void {
                            self.sender.pending.deinit();
                        }
                        fn promote(self: *Op) void {
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            const allocator = self.getEnv().getAllocator() catch |err| return self.finish(.{ .err = err });
                            const handle = if (owned) resource.Handle(Connection, Connection.View).init(allocator) catch |err| return self.finish(.{ .err = err }) else {};
                            const out_owner = if (owned) handle.ptr.? else self.sender.output;
                            connection.installSlot(
                                out_owner,
                                self.sender.pending.context,
                                self.fd,
                                self.sender.pending.framer,
                                allocator,
                                if (comptime has_tls) self.session else null,
                                true,
                            );
                            if (comptime has_pool) {
                                if (self.sender.pending.pool) |pool| out_owner.setReceivePool(pool);
                            }
                            if (comptime has_tls) self.session = null;
                            self.fd = -1;
                            if (comptime !owned) self.reserved = false;
                            if (comptime owned) {
                                self.finish(.{ .value = .{handle} });
                            } else {
                                self.finish(.{ .value = .{} });
                            }
                        }
                        fn releaseSecure(self: *Op) void {
                            if (comptime has_tls) {
                                if (self.secure) |*secure| secure.deinit();
                                self.secure = null;
                            }
                        }
                        fn finish(self: *Op, completion: completions.Completion(ResultValues)) void {
                            if (comptime has_tls) {
                                if (self.session) |*session| session.deinit();
                                self.session = null;
                            }
                            if (self.fd >= 0) os.close(self.fd) catch {};
                            self.fd = -1;
                            if (comptime !owned) {
                                if (self.reserved) {
                                    self.reserved = false;
                                    connection.abandonSlot(self.sender.output);
                                }
                            }
                            self.releaseSecure();
                            self.receiver.complete(completion);
                        }
                        const HandshakeReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) receiver_contract.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), result: anyerror!tls.Drive(C).Values) void {
                                _ = result catch |err| return self.retire(.{ .err = err });
                                self.retire(.{ .value = .{} });
                            }
                            pub fn setStopped(self: @This()) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: @This(), completion: completions.Completion(Empty)) void {
                                self.op.handshake_result = completion;
                                lifetime.cleanupOperation(&self.op.handshake);
                                self.op.onHandshaken();
                            }
                        };
                        fn onHandshaken(self: *Op) void {
                            switch (self.handshake_result) {
                                .value => self.promote(),
                                .err => |err| self.finish(.{ .err = err }),
                                .stopped => self.finish(.stopped),
                            }
                        }
                    };
                }
                pub fn connectInto(self: Sender, out: anytype, receiver: anytype) void {
                    out.* = .{ .sender = self, .receiver = .init(receiver) };
                }
            };
        }

        /// Convenience accept sender: reserves external output upfront (when `!owned`),
        /// runs guarded `accept`, then hands off directly to `OpenPending`.
        fn AcceptCombined(comptime owned: bool) type {
            const ResultValues = if (owned) @Tuple(&.{resource.Handle(Connection, Connection.View)}) else Empty;
            const OpenSender = if (owned) Pending.Open else Pending.OpenInto;
            return struct {
                listener: *Self,
                output: if (owned) void else *Connection,
                pub const Values = ResultValues;
                const Sender = @This();

                pub fn Operation(comptime R: type) type {
                    return struct {
                        sender: Sender,
                        receiver: receivers.Receiver(ResultValues, R),
                        open_connected: bool = false,
                        reserved: if (!owned) bool else void = if (!owned) false else {},
                        child: union {
                            accept: operation_contract.ChildOf(GuardedAccept, AcceptReceiver),
                            open: operation_contract.ChildOf(OpenSender, receivers.Receiver(ResultValues, R)),
                        } = undefined,
                        const Op = @This();

                        pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                            return self.receiver.getEnv();
                        }
                        pub fn start(self: *Op) void {
                            if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                            if (comptime !owned) {
                                connection.reserveSlot(self.sender.output) catch |err| return self.receiver.setValue(err);
                                self.reserved = true;
                            }
                            const guarded = resource.guard(self.sender.listener.slot.control(), fluent.asSender(AcceptRaw{ .listener = self.sender.listener }));
                            self.child = .{ .accept = undefined };
                            receivers.connectChild(&self.child.accept, guarded, AcceptReceiver{ .op = self });
                            self.child.accept.start();
                        }
                        // Retire the OpenPending child before reusing its union slot.
                        pub const reset = deinit;
                        const OpenOp = operation_contract.ChildOf(OpenSender, receivers.Receiver(ResultValues, R));
                        const Release = lifetime.Visit(*Op, .deinit, &.{OpenOp}, takeOpen);
                        pub fn deinit(self: *Op) Release.Result {
                            return Release.run(self);
                        }
                        fn takeOpen(self: *Op, comptime _: usize) ?*OpenOp {
                            if (!self.open_connected) return null;
                            self.open_connected = false;
                            return &self.child.open;
                        }
                        fn releaseReservation(self: *Op) void {
                            if (comptime !owned) {
                                if (self.reserved) {
                                    self.reserved = false;
                                    connection.abandonSlot(self.sender.output);
                                }
                            }
                        }
                        const AcceptReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) receiver_contract.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), result: anyerror!AcceptRaw.Values) void {
                                const values = result catch |err| {
                                    self.op.releaseReservation();
                                    self.op.receiver.setValue(err);
                                    return;
                                };
                                const op = self.op;
                                op.releaseReservation();
                                const pending = values[0];
                                const open_sender = if (comptime owned) pending.open() else pending.openInto(op.sender.output);
                                op.child = .{ .open = undefined };
                                receivers.connectChild(&op.child.open, open_sender, op.receiver);
                                op.open_connected = true;
                                op.child.open.start();
                            }
                            pub fn setStopped(self: @This()) void {
                                self.op.releaseReservation();
                                self.op.receiver.setStopped();
                            }
                        };
                    };
                }
                pub fn connectInto(self: Sender, out: anytype, receiver: anytype) void {
                    out.* = .{ .sender = self, .receiver = .init(receiver) };
                }
            };
        }
    };
}

pub fn DatagramListener(comptime C: type, comptime F: type) type {
    const Connection = connection.Connection(C, F);
    return struct {
        socket: Connection = .{},
        const Self = @This();
        pub const Close = Connection.Close;

        pub fn discard(self: *Self) void {
            self.socket.discard();
        }
        pub fn close(self: *Self) Close {
            return self.socket.close();
        }
        pub fn localEndpoint(self: *Self) !Address {
            return self.socket.localEndpoint();
        }
        pub fn view(self: *Self) View {
            return .{ .socket = self.socket.view() };
        }

        pub const View = struct {
            socket: Connection.View,
            pub const Send = Connection.View.Send;
            pub const Receive = Connection.View.Receive;
            pub const ReceiveInto = Connection.View.ReceiveInto;
            pub const OwnedReceive = Connection.OwnedReceive;
            pub const OwnedMessage = Connection.View.OwnedMessage;
            pub const Message = Connection.Frame;
            pub const Received = Connection.Received;
            pub fn localEndpoint(self: @This()) !Address {
                return self.socket.localEndpoint();
            }
            pub fn send(self: @This(), payload: []const u8, ctx: message.Context) Send {
                return self.socket.send(payload, ctx);
            }
            pub fn receive(self: @This(), options: message.ReceiveOptions) Receive {
                return self.socket.receive(options);
            }
            pub fn receiveInto(self: @This(), storage: []u8, options: message.ReceiveOptions) ReceiveInto {
                return self.socket.receiveInto(storage, options);
            }
        };
    };
}

/// Package-internal helpers for Preconnection.
pub fn reserveSlot(l: anytype) !void {
    const T = @typeInfo(@TypeOf(l)).pointer.child;
    if (@hasField(T, "socket")) return connection.reserveSlot(&l.socket);
    return l.slot.reserve();
}
pub fn abandonSlot(l: anytype) void {
    const T = @typeInfo(@TypeOf(l)).pointer.child;
    if (@hasField(T, "socket")) return connection.abandonSlot(&l.socket);
    l.slot.abandon();
}
pub fn installStreamSlot(l: anytype, ctx: anytype, fd: i32, framer: anytype, secure: ?tls.Context, timeout_ns: ?u64) void {
    const has_secure = @typeInfo(@TypeOf(l.slot.data.secure)) != .void;
    l.slot.publish(ctx, fd, .{
        .framer = framer,
        .secure = if (comptime has_secure) secure else {},
        .timeout_ns = timeout_ns,
    });
}
pub fn installDatagramSlot(l: anytype, ctx: anytype, fd: i32, framer: anytype, allocator: std.mem.Allocator) void {
    connection.installSlot(&l.socket, ctx, fd, framer, allocator, null, false);
}
pub fn isTlsOwner(l: anytype) bool {
    const has_secure = @typeInfo(@TypeOf(l.slot.data.secure)) != .void;
    return if (comptime has_secure) l.slot.data.secure != null else false;
}
