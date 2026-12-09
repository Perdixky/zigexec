//! Stream and datagram listeners, separated from Preconnection dialing logic.
const std = @import("std");
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const resource = @import("../io/resource.zig");
const os = @import("../os/linux.zig");
const message = @import("message.zig");
const tls = @import("tls.zig");
const owner = @import("owner.zig");
const Address = @import("endpoint.zig").Address;
const linux = std.os.linux;
const Empty = ex.Values(.{});

pub fn setNonblocking(fd: i32) !void {
    const old = try os.checked(linux.fcntl(fd, linux.F.GETFL, 0));
    const flag: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = try os.checked(linux.fcntl(fd, linux.F.SETFL, old | flag));
}

pub fn StreamListener(comptime C: type, comptime F: type) type {
    const Connection = @import("connection.zig").Connection(C, F);
    const has_tls = tls.available();
    return struct {
        slot: Slot = .{},
        const Self = @This();
        const Slot = owner.Slot(C, Data);
        const Data = struct {
            framer: F,
            secure: if (has_tls) ?tls.Context else void = if (has_tls) null else {},
            alpn: if (has_tls) ?[]const u8 else void = if (has_tls) null else {},
            timeout_ns: ?u64,
            pub fn deinit(self: *@This()) void {
                if (comptime has_tls) if (self.secure) |*secure| secure.deinit();
            }
        };

        pub const Close = Slot.Close;
        pub fn context(self: *const Self) C {
            return self.slot.context();
        }
        pub fn reserve(self: *Self) !void {
            return self.slot.reserve();
        }
        pub fn abandon(self: *Self) void {
            self.slot.abandon();
        }
        pub fn install(self: *Self, ctx: C, fd: i32, framer: F, secure: ?tls.Context, alpn: ?[]const u8, timeout_ns: ?u64) void {
            self.slot.publish(ctx, fd, .{
                .framer = framer,
                .secure = if (comptime has_tls) secure else {},
                .alpn = if (comptime has_tls) alpn else {},
                .timeout_ns = timeout_ns,
            });
        }
        pub fn localEndpoint(self: *Self) !Address {
            return self.slot.localEndpoint();
        }
        pub fn isTls(self: *const Self) bool {
            return if (comptime has_tls) self.slot.data.secure != null else false;
        }
        pub fn close(self: *Self) Close {
            return self.slot.close();
        }
        pub fn view(self: *Self) View {
            return .{ .owner = self };
        }

        pub const View = struct {
            owner: *Self,
            pub const Admission = struct { context: *anyopaque, run: *const fn (*anyopaque) void };
            pub const ConnectionOwner = Connection;
            pub const Context = C;
            pub const Accept = ex.Sender(resource.Guard(ex.Sender(AcceptImpl)));
            pub fn accept(self: @This(), output: *Connection) Accept {
                return self.acceptWithAdmission(output, null);
            }
            pub fn acceptWithAdmission(self: @This(), output: *Connection, admission: ?Admission) Accept {
                return resource.guard(self.owner.slot.control(), ex.asSender(AcceptImpl{ .listener = self.owner, .output = output, .admission = admission }));
            }
            pub fn localEndpoint(self: @This()) !Address {
                return self.owner.localEndpoint();
            }
            pub fn control(self: @This()) *resource.Control {
                return self.owner.slot.control();
            }
        };

        const AcceptImpl = struct {
            listener: *Self,
            output: *Connection,
            admission: ?View.Admission,
            pub const Values = Empty;
            pub fn Operation(comptime R: type) type {
                const Handshake = ex.time.WithOptionalTimeout(C, tls.Drive(C));
                return struct {
                    sender: AcceptImpl,
                    receiver: ex.TypedReceiver(Empty, R),
                    child: union {
                        accept: ex.meta.OperationOf(ex.io.Accept(C), *Op),
                        handshake: if (has_tls) ex.meta.OperationOf(Handshake, HandshakeReceiver) else void,
                    } = undefined,
                    fd: i32 = -1,
                    session: if (has_tls) ?tls.Session else void = if (has_tls) null else {},
                    const Op = @This();
                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        self.sender.output.reserve() catch |err| return self.receiver.setError(err);
                        const fd = self.sender.listener.slot.fd();
                        const ctx = self.sender.listener.slot.context();
                        self.child = .{ .accept = undefined };
                        core.connectChild(&self.child.accept, ex.io.accept(ctx, fd, linux.SOCK.CLOEXEC), self);
                        self.child.accept.start();
                    }
                    pub fn setValue(self: *Op, value: *const ex.io.Accept(C).Values) void {
                        self.fd = value[0];
                        if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                        const listener = &self.sender.listener.slot;
                        // Accepted TCP sockets inherit TCP_NODELAY from the listening socket on Linux.
                        // Avoid a redundant setsockopt per accept that can fail with ECONNRESET on fast peer RST.
                        if (self.sender.admission) |admission| admission.run(admission.context);
                        if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                        if (comptime !has_tls) return self.promote();
                        const secure = listener.data.secure orelse return self.promote();
                        setNonblocking(self.fd) catch |err| return self.finish(.{ .err = err });
                        self.session = tls.Session.init(secure, self.fd, null, listener.data.alpn) catch |err| return self.finish(.{ .err = err });
                        const ctx = listener.context();
                        const handshake = tls.drive(ctx, &self.session.?, .handshake);
                        self.child = .{ .handshake = undefined };
                        core.connectChild(&self.child.handshake, ex.time.withOptionalTimeout(ctx, handshake, listener.data.timeout_ns), HandshakeReceiver{ .op = self });
                        self.child.handshake.start();
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.finish(.{ .err = err });
                    }
                    pub fn setStopped(self: *Op) void {
                        self.finish(.stopped);
                    }
                    fn promote(self: *Op) void {
                        if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                        const listener = &self.sender.listener.slot;
                        const allocator = self.getEnv().allocator orelse std.heap.page_allocator;
                        self.sender.output.install(listener.context(), self.fd, listener.data.framer, allocator, if (comptime has_tls) self.session else null, true);
                        if (comptime has_tls) self.session = null;
                        self.fd = -1;
                        self.finish(.{ .value = .{} });
                    }
                    fn finish(self: *Op, completion: ex.Completion(Empty)) void {
                        if (comptime has_tls) if (self.session) |*session| session.deinit();
                        if (self.fd >= 0) os.close(self.fd) catch {};
                        if (completion != .value) self.sender.output.abandon();
                        self.receiver.complete(&completion);
                    }
                    const HandshakeReceiver = struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) ex.EnvOf(R) {
                            return self.op.getEnv();
                        }
                        pub fn setValue(self: @This(), _: *const tls.Drive(C).Values) void {
                            self.retire(.{ .value = .{} });
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            self.retire(.{ .err = err });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.retire(.stopped);
                        }
                        fn retire(self: @This(), completion: ex.Completion(Empty)) void {
                            ex.cleanupOperation(&self.op.child.handshake, Retired{ .op = self.op, .result = completion });
                        }
                    };
                    const Retired = struct {
                        op: *Op,
                        result: ex.Completion(Empty),
                        pub fn run(self: @This()) void {
                            if (self.result == .value) self.op.promote() else self.op.finish(self.result);
                        }
                    };
                };
            }
            pub fn connectInto(self: AcceptImpl, out: anytype, receiver: anytype) void {
                out.* = .{ .sender = self, .receiver = .init(receiver) };
            }
        };
    };
}

pub fn DatagramListener(comptime C: type, comptime F: type) type {
    const Connection = @import("connection.zig").Connection(C, F);
    return struct {
        socket: Connection = .{},
        const Self = @This();
        pub const Close = Connection.Close;

        pub fn reserve(self: *Self) !void {
            return self.socket.reserve();
        }
        pub fn abandon(self: *Self) void {
            self.socket.abandon();
        }
        pub fn install(self: *Self, ctx: C, fd: i32, config: F, allocator: std.mem.Allocator, session: ?tls.Session, connected: bool) void {
            std.debug.assert(!connected and session == null);
            self.socket.install(ctx, fd, config, allocator, null, false);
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
            pub const Messages = Connection.View.Messages;
            pub const Message = Connection.Frame;
            pub const Slot = Connection.MessageSlot;
            pub fn localEndpoint(self: @This()) !Address {
                return self.socket.localEndpoint();
            }
            pub fn send(self: @This(), payload: []const u8, ctx: message.Context) Send {
                return self.socket.send(payload, ctx);
            }
            pub fn receive(self: @This(), output: *Slot, options: message.ReceiveOptions) Receive {
                return self.socket.receive(output, options);
            }
            pub fn messages(self: @This(), options: message.ReceiveOptions) Messages {
                return self.socket.messages(options);
            }
        };
    };
}
