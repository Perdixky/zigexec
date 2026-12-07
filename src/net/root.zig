//! Linux stream and datagram sockets. Views borrow a stable owner.
const std = @import("std");
const ex = @import("../root.zig");
const PullSequence = @import("../seq/pull.zig").Pull;
const linux = std.os.linux;
const os = @import("../io/linux.zig");
const res = @import("../io/resource.zig");
const prep = @import("../io/prepared.zig");
const raw = @import("../io/sender.zig");
const lazy = @import("../io/lazy.zig");
const core = @import("../execution/protocol.zig");
const Guarded = @import("../seq/guarded.zig").Guarded;
const callable = @import("../detail/callable.zig");
pub const Endpoint = @import("endpoint.zig").Endpoint;

pub const ListenOptions = struct { backlog: u31 = 128, reuse_address: bool = true };
pub const DialOptions = struct { deadline: ?ex.time.Instant = null };
pub const DatagramOptions = struct { reuse_address: bool = false };
pub const ChunkOptions = struct {
    size: usize = 16 * 1024,
    allocator: ?std.mem.Allocator = null,
    /// Optional buffer pool on the same reactor. The pool defines the chunk size.
    pool: ?*ex.IoUring.ProvidedBufferPool = null,
};

pub fn TcpStream(comptime C: type) type {
    return res.Owner(TcpStreamView(C), C);
}
pub fn Listener(comptime C: type) type {
    return res.Owner(ListenerView(C), C);
}
pub fn DatagramSocket(comptime C: type) type {
    return res.Owner(DatagramSocketView(C), C);
}
pub fn Accepted(comptime C: type) type {
    return res.Ticket(C, TcpStreamView(C), Endpoint);
}
pub fn AcceptedView(comptime C: type) type {
    return struct { stream: TcpStreamView(C), peer: Endpoint };
}

fn localEndpoint(fd: i32) !Endpoint {
    var address: Endpoint.Address = .{};
    _ = try os.checked(linux.getsockname(fd, address.ptr(), &address.len));
    return Endpoint.decode(&address);
}

pub fn TcpStreamView(comptime C: type) type {
    return struct {
        context: C,
        fd: i32,
        control: ?*res.Control = null,
        pool: ?*ex.IoUring.ProvidedBufferPool = null,
        const Self = @This();

        pub const Recv = ex.Sender(res.Guard(ex.io.Recv(C)));
        pub const ReadSome = Recv;
        pub const RecvExact = ex.Sender(res.Guard(ex.io.RecvExact(C)));
        pub const Send = ex.Sender(res.Guard(ex.io.Send(C)));
        pub const SendAll = ex.Sender(res.Guard(ex.io.SendAll(C)));
        pub const WriteAll = SendAll;
        pub const ShutdownWrite = ex.Sender(res.Guard(ex.Sender(raw.Sender(C, .shutdown))));
        pub const Chunks = ChunkSequence(C);

        pub fn recv(self: Self, buffer: []u8) Recv {
            return res.guard(self.control, ex.io.recv(self.context, self.fd, buffer, 0));
        }
        pub const readSome = recv;
        pub fn recvExact(self: Self, buffer: []u8) RecvExact {
            return res.guard(self.control, ex.io.recvExact(self.context, self.fd, buffer));
        }
        pub fn send(self: Self, buffer: []const u8) Send {
            return res.guard(self.control, ex.io.send(self.context, self.fd, buffer, 0));
        }
        pub fn sendAll(self: Self, buffer: []const u8) SendAll {
            return res.guard(self.control, ex.io.sendAll(self.context, self.fd, buffer, 0));
        }
        pub const writeAll = sendAll;
        pub fn shutdownWrite(self: Self) ShutdownWrite {
            return res.guard(self.control, raw.make(.shutdown, self.context, .{ .shutdown = .{ .fd = self.fd, .how = linux.SHUT.WR } }));
        }
        pub fn chunks(self: Self, options: ChunkOptions) Chunks {
            var selected = options;
            selected.pool = options.pool orelse self.pool;
            return .{ .sequence = .{ .stream = self, .options = selected }, .control = self.control };
        }
    };
}

fn ChunkProducer(comptime C: type) type {
    const Read = ex.io.Recv(C);
    return struct {
        stream: TcpStreamView(C),
        options: ChunkOptions,
        storage: ?[]u8 = null,
        allocator: ?std.mem.Allocator = null,
        const Self = @This();

        const Count = struct {
            producer: *Self,
            pub fn call(self: @This(), count: usize) ?[]const u8 {
                return if (count == 0) null else self.producer.storage.?[0..count];
            }
        };
        const Allocate = struct {
            producer: *Self,
            pub fn call(self: @This(), env: ex.Env) !Read.Then(Count) {
                const p = self.producer;
                if (p.storage == null) {
                    if (p.options.size == 0 or p.options.size > std.math.maxInt(u32)) return error.InvalidBufferLength;
                    const allocator = p.options.allocator orelse try env.getAllocator();
                    p.storage = try allocator.alloc(u8, p.options.size);
                    p.allocator = allocator;
                }
                // The subscription holds the stream lease and forwards its stop token.
                return ex.io.recv(p.stream.context, p.stream.fd, p.storage.?, 0).then(Count, .{p});
            }
        };
        pub fn pull(self: *Self) ex.ReadEnv.LetValue(Allocate) {
            return ex.readEnv().letValue(Allocate, .{self});
        }
        pub fn finish(self: *Self) void {
            if (self.storage) |storage| self.allocator.?.free(storage);
        }
    };
}

pub fn ChunkSequence(comptime C: type) type {
    return Guarded(ChunkSource(C));
}

fn ChunkSource(comptime C: type) type {
    const Pull = PullSequence(ChunkProducer(C));
    return struct {
        stream: TcpStreamView(C),
        options: ChunkOptions,
        pub const Item = Pull.Item;
        const Self = @This();

        pub fn Subscription(comptime R: type) type {
            if (C != *ex.IoUring) return Pull.Subscription(R);
            return struct {
                source: Self,
                receiver: R,
                active: union {
                    single: Pull.Subscription(R),
                    selected: ex.IoUring.RecvSequence.Subscription(R),
                } = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.source.options.pool) |pool| {
                        if (pool.context != self.source.stream.context)
                            return self.receiver.setError(error.BufferPoolContextMismatch);
                        const sequence: ex.IoUring.RecvSequence = .{ .pool = pool, .fd = self.source.stream.fd };
                        self.active = .{ .selected = undefined };
                        sequence.subscribeInto(&self.active.selected, self.receiver);
                        return self.active.selected.start();
                    }
                    self.active = .{ .single = undefined };
                    self.source.single().subscribeInto(&self.active.single, self.receiver);
                    self.active.single.start();
                }
            };
        }

        fn single(self: Self) Pull {
            return .{ .producer = .{ .stream = self.stream, .options = self.options } };
        }

        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            if (C == *ex.IoUring) {
                out.* = .{ .source = self, .receiver = receiver };
            } else self.single().subscribeInto(out, receiver);
        }
    };
}

pub fn ListenerView(comptime C: type) type {
    return struct {
        context: C,
        fd: i32,
        control: ?*res.Control = null,
        const Self = @This();

        pub const AcceptRaw = AcceptedLeaf(C);
        pub const Accept = ex.Sender(res.Expose(C, TcpStreamView(C), Endpoint, AcceptRaw));
        pub const Connections = Guarded(PullSequence(ConnectionProducer(C)));

        pub fn localEndpoint(self: Self) !Endpoint {
            if (self.control) |control| {
                if (!control.acquire()) return error.ResourceClosed;
            }
            defer if (self.control) |control| control.drop();
            return endpointFor(self.fd);
        }
        pub fn accept(self: Self) Accept {
            return res.expose(C, TcpStreamView(C), Endpoint, self.acceptRaw());
        }
        pub fn acceptRaw(self: Self) AcceptRaw {
            return res.guard(self.control, prep.make(.accept_peer, self.context, AcceptPeer(C){ .context = self.context, .fd = self.fd }));
        }
        pub fn connections(self: Self) Connections {
            return .{ .sequence = .{ .producer = .{ .listener = self } }, .control = self.control };
        }
    };
}
const endpointFor = localEndpoint;

pub fn AcceptedLeaf(comptime C: type) type {
    return ex.Sender(res.Guard(ex.Sender(prep.Prepared(C, .accept_peer, AcceptPeer(C)))));
}
fn AcceptPeer(comptime C: type) type {
    return struct {
        context: C,
        fd: i32,
        pub const State = Endpoint.Address;
        pub const Values = ex.Values(.{res.Acquired(C, Endpoint)});
        pub fn prepare(self: @This(), state: *State) !ex.io.Description {
            state.* = .{};
            return .{ .accept_peer = .{ .fd = self.fd, .flags = linux.SOCK.CLOEXEC, .address = state.ptr(), .length = &state.len } };
        }
        pub fn decode(self: @This(), state: *State, values: ex.Values(.{i32})) !Values {
            const fd = values[0];
            errdefer os.close(fd) catch {};
            return .{.{ .context = self.context, .fd = fd, .meta = try Endpoint.decode(state) }};
        }
    };
}

fn ConnectionProducer(comptime C: type) type {
    return struct {
        listener: ListenerView(C),
        owner: TcpStream(C) = .{},
        const Self = @This();
        const Borrow = struct {
            producer: *Self,
            pub fn call(self: @This(), value: res.Acquired(C, Endpoint)) ?AcceptedView(C) {
                self.producer.owner.adopt(value.context, value.fd);
                return .{ .stream = self.producer.owner.view(), .peer = value.meta };
            }
        };
        pub fn pull(self: *Self) AcceptedLeaf(C).Then(Borrow) {
            return self.listener.acceptRaw().then(Borrow, .{self});
        }
        pub fn retire(self: *Self) TcpStream(C).Close {
            return self.owner.close();
        }
    };
}

fn Bind(comptime C: type, comptime stream: bool) type {
    return struct {
        context: C,
        endpoint: Endpoint,
        reuse_address: bool,
        backlog: u31 = 0,
        pub const Values = ex.Values(.{res.Acquired(C, void)});

        pub fn run(self: @This()) !Values {
            var address = try self.endpoint.encode();
            const fd: i32 = @intCast(try os.checked(linux.socket(address.storage.family, (if (stream) linux.SOCK.STREAM else linux.SOCK.DGRAM) | linux.SOCK.CLOEXEC, 0)));
            errdefer os.close(fd) catch {};
            if (self.reuse_address and self.endpoint != .unix) {
                const one: i32 = 1;
                _ = try os.checked(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one).ptr, @sizeOf(i32)));
            }
            _ = try os.checked(linux.bind(fd, address.ptr(), address.len));
            if (stream) _ = try os.checked(linux.listen(fd, self.backlog));
            return .{.{ .context = self.context, .fd = fd, .meta = {} }};
        }
    };
}
pub fn BindListener(comptime C: type) type {
    return ex.Sender(lazy.Lazy(Bind(C, true)));
}
pub const BoundListener = BindListener;
pub fn bindListener(context: anytype, endpoint: Endpoint, options: ListenOptions) BindListener(@TypeOf(context)) {
    return lazy.make(Bind(@TypeOf(context), true){ .context = context, .endpoint = endpoint, .reuse_address = options.reuse_address, .backlog = options.backlog });
}
pub fn Listen(comptime C: type) type {
    return ex.Sender(res.Expose(C, ListenerView(C), void, BindListener(C)));
}
pub fn listen(context: anytype, endpoint: Endpoint, options: ListenOptions) Listen(@TypeOf(context)) {
    const C = @TypeOf(context);
    return res.expose(C, ListenerView(C), void, bindListener(context, endpoint, options));
}
pub fn WithListener(comptime C: type, comptime Handler: type) type {
    return ex.Sender(res.Scoped(C, ListenerView(C), BindListener(C), callable.Stored(Handler)));
}
pub fn withListener(context: anytype, endpoint: Endpoint, options: ListenOptions, handler: anytype) WithListener(@TypeOf(context), @TypeOf(handler)) {
    const C = @TypeOf(context);
    return res.scoped(C, ListenerView(C), bindListener(context, endpoint, options), handler);
}

fn DialImpl(comptime C: type) type {
    return struct {
        context: C,
        endpoint: Endpoint,
        deadline: ?ex.time.Instant,
        pub const Values = ex.Values(.{res.Acquired(C, void)});
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            const Timed = ex.time.WithDeadline(C, ex.io.Connect(C));
            return struct {
                sender: Self,
                address: Endpoint.Address = undefined,
                fd: i32 = -1,
                child: union { connect: ex.meta.OperationOf(ex.io.Connect(C), *Op), timed: ex.meta.OperationOf(Timed, *Op) } = undefined,
                timed: bool = false,
                receiver: ex.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) ex.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (self.sender.deadline) |deadline| if (deadline.nanoseconds <= ex.time.Instant.now().nanoseconds)
                        return self.receiver.setError(error.TimedOut);
                    self.address = self.sender.endpoint.encode() catch |err| return self.receiver.setError(err);
                    self.fd = @intCast(os.checked(linux.socket(self.address.storage.family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)) catch |err| return self.receiver.setError(err));
                    const target = ex.io.connect(self.sender.context, self.fd, @ptrCast(self.address.ptr()), self.address.len);
                    if (self.sender.deadline) |deadline| {
                        self.timed = true;
                        self.child = .{ .timed = undefined };
                        core.connectChild(&self.child.timed, ex.time.withDeadline(self.sender.context, target, deadline), self);
                        self.child.timed.start();
                    } else {
                        self.child = .{ .connect = undefined };
                        core.connectChild(&self.child.connect, target, self);
                        self.child.connect.start();
                    }
                }
                pub fn setValue(self: *Op, _: *const ex.Values(.{})) void {
                    self.retire(.{ .value = .{.{ .context = self.sender.context, .fd = self.fd, .meta = {} }} });
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.retire(.{ .err = err });
                }
                pub fn setStopped(self: *Op) void {
                    self.retire(.stopped);
                }
                const Retired = struct {
                    op: *Op,
                    result: ex.Completion(Values),
                    pub fn run(self: @This()) void {
                        const op = self.op;
                        if (self.result == .value) {
                            op.output = self.result.value;
                            return op.receiver.setValue(&op.output);
                        }
                        os.close(op.fd) catch {};
                        op.receiver.complete(&self.result);
                    }
                };
                fn retire(self: *Op, result: ex.Completion(Values)) void {
                    const next = Retired{ .op = self, .result = result };
                    if (self.timed) ex.cleanupOperation(&self.child.timed, next) else next.run();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn Dial(comptime C: type) type {
    return ex.Sender(res.Expose(C, TcpStreamView(C), void, DialRaw(C)));
}
pub fn dial(context: anytype, endpoint: Endpoint, options: DialOptions) Dial(@TypeOf(context)) {
    const C = @TypeOf(context);
    return res.expose(C, TcpStreamView(C), void, dialRaw(context, endpoint, options));
}
pub fn DialRaw(comptime C: type) type {
    return ex.Sender(DialImpl(C));
}
pub fn dialRaw(context: anytype, endpoint: Endpoint, options: DialOptions) DialRaw(@TypeOf(context)) {
    return ex.asSender(DialImpl(@TypeOf(context)){ .context = context, .endpoint = endpoint, .deadline = options.deadline });
}
pub fn WithConnection(comptime C: type, comptime Handler: type) type {
    return ex.Sender(res.Scoped(C, TcpStreamView(C), DialRaw(C), callable.Stored(Handler)));
}
pub fn withConnection(context: anytype, endpoint: Endpoint, options: DialOptions, handler: anytype) WithConnection(@TypeOf(context), @TypeOf(handler)) {
    const C = @TypeOf(context);
    return res.scoped(C, TcpStreamView(C), dialRaw(context, endpoint, options), handler);
}

pub const DatagramInfo = struct { copied_len: usize, peer: ?Endpoint, truncated: bool };

const ReceiveFrom = struct {
    fd: i32,
    buffer: []u8,
    pub const Values = ex.Values(.{DatagramInfo});
    pub const State = struct { address: Endpoint.Address, msg: linux.msghdr, iov: std.posix.iovec };
    pub fn prepare(self: @This(), state: *State) !ex.io.Description {
        state.address = .{};
        state.iov = .{ .base = self.buffer.ptr, .len = self.buffer.len };
        state.msg = .{ .name = state.address.ptr(), .namelen = state.address.len, .iov = @ptrCast(&state.iov), .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
        return .{ .recvmsg = .{ .fd = self.fd, .msg = &state.msg } };
    }
    pub fn decode(self: @This(), state: *State, result: ex.Values(.{usize})) !Values {
        state.address.len = state.msg.namelen;
        const peer = if (state.address.len == 0) null else try Endpoint.decode(&state.address);
        return .{.{ .copied_len = @min(result[0], self.buffer.len), .peer = peer, .truncated = state.msg.flags & linux.MSG.TRUNC != 0 }};
    }
};

const SendDatagram = struct {
    fd: i32,
    buffer: []const u8,
    peer: Endpoint,
    pub const Values = ex.Values(.{usize});
    pub const State = struct { address: Endpoint.Address, msg: linux.msghdr_const, iov: std.posix.iovec_const };
    pub fn prepare(self: @This(), state: *State) !ex.io.Description {
        state.address = try self.peer.encode();
        state.iov = .{ .base = self.buffer.ptr, .len = self.buffer.len };
        state.msg = .{ .name = state.address.ptr(), .namelen = state.address.len, .iov = @ptrCast(&state.iov), .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
        return .{ .sendmsg = .{ .fd = self.fd, .msg = &state.msg } };
    }
    pub fn decode(self: @This(), _: *State, result: Values) !Values {
        if (result[0] != self.buffer.len) return error.ShortDatagramWrite;
        return result;
    }
};

pub fn DatagramSocketView(comptime C: type) type {
    return struct {
        context: C,
        fd: i32,
        control: ?*res.Control = null,
        const Self = @This();

        pub const RecvFrom = ex.Sender(res.Guard(ex.Sender(prep.Prepared(C, .recvmsg, ReceiveFrom))));
        pub const SendTo = ex.Sender(res.Guard(ex.Sender(prep.Prepared(C, .sendmsg, SendDatagram))));

        pub fn localEndpoint(self: Self) !Endpoint {
            if (self.control) |control| {
                if (!control.acquire()) return error.ResourceClosed;
            }
            defer if (self.control) |control| control.drop();
            return endpointFor(self.fd);
        }
        pub fn recvFrom(self: Self, buffer: []u8) RecvFrom {
            return res.guard(self.control, prep.make(.recvmsg, self.context, ReceiveFrom{ .fd = self.fd, .buffer = buffer }));
        }
        pub fn sendTo(self: Self, buffer: []const u8, peer: Endpoint) SendTo {
            return res.guard(self.control, prep.make(.sendmsg, self.context, SendDatagram{ .fd = self.fd, .buffer = buffer, .peer = peer }));
        }
    };
}

pub fn BindDatagram(comptime C: type) type {
    return ex.Sender(res.Expose(C, DatagramSocketView(C), void, ex.Sender(lazy.Lazy(Bind(C, false)))));
}
pub fn bindDatagram(context: anytype, endpoint: Endpoint, options: DatagramOptions) BindDatagram(@TypeOf(context)) {
    const C = @TypeOf(context);
    const sender = lazy.make(Bind(C, false){ .context = context, .endpoint = endpoint, .reuse_address = options.reuse_address });
    return res.expose(C, DatagramSocketView(C), void, sender);
}

pub const unix = struct {
    pub const Listen = @import("root.zig").Listen;
    pub const Dial = @import("root.zig").Dial;
    pub const BindDatagram = @import("root.zig").BindDatagram;
    pub const listen = @import("root.zig").listen;
    pub const dial = @import("root.zig").dial;
    pub const bindDatagram = @import("root.zig").bindDatagram;
    pub const path = Endpoint.unixPath;
    pub const abstract = Endpoint.unixAbstract;
};

pub const ServeBufferOptions = @import("serve.zig").BufferOptions;
pub const ServeOptions = @import("serve.zig").Options;
pub const Serve = @import("serve.zig").Serve;
pub const serve = @import("serve.zig").serve;
pub const ServeOn = @import("serve.zig").ServeOn;
pub const serveOn = @import("serve.zig").serveOn;

pub const ResolveOptions = @import("resolve.zig").Options;
pub const DialHostOptions = @import("resolve.zig").DialHostOptions;
pub const Addresses = @import("resolve.zig").Addresses;
pub const AddressList = @import("resolve.zig").AddressList;
pub const resolve = @import("resolve.zig").resolve;
pub const Resolve = @import("resolve.zig").Resolve;
pub const dialHost = @import("resolve.zig").dialHost;
pub const DialHost = @import("resolve.zig").DialHost;
