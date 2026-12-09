const std = @import("std");
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const os = @import("../os/linux.zig");
const candidates = @import("candidates.zig");
const framing = @import("framing.zig");
const listener = @import("listener.zig");
const tls = @import("tls.zig");
const linux = std.os.linux;
const Endpoint = candidates.Endpoint;
const Address = candidates.Address;
const Empty = ex.Values(.{});

pub const Preference = enum { indifferent, require, prohibit, prefer, avoid };
pub const Options = struct {
    local: ?Endpoint = null,
    remote: ?Endpoint = null,
    transport: framing.Transport = .reliable_stream,
    security: tls.Security = .verified,
    reliable: Preference = .indifferent,
    ordered: Preference = .indifferent,
    message_boundaries: Preference = .indifferent,
};
pub const InitiateOptions = struct {
    deadline: ?ex.time.Instant = null,
    worker: ?*ex.io.Worker = null,
    tcp_nodelay: bool = false,
};
pub const ListenOptions = struct {
    backlog: u31 = 128,
    reuse_address: bool = true,
    worker: ?*ex.io.Worker = null,
    deadline: ?ex.time.Instant = null,
    tcp_nodelay: bool = false,
    handshake_timeout_ns: ?u64 = 10 * std.time.ns_per_s,
};

pub fn preconnection(options: Options, framer: anytype) Preconnection(*ex.IoUring, @TypeOf(framer)) {
    return forContext(*ex.IoUring, options, framer);
}

pub fn forContext(comptime C: type, options: Options, framer: anytype) Preconnection(C, @TypeOf(framer)) {
    return .{ .options = options, .framer = framer };
}

fn compatible(preference: Preference, present: bool) bool {
    return switch (preference) {
        .require => present,
        .prohibit => !present,
        else => true,
    };
}

pub fn Preconnection(comptime C: type, comptime F: type) type {
    const stream = F.transport == .reliable_stream;
    const has_tls = stream and tls.available();
    const Conn = @import("connection.zig").Connection(C, F);
    return struct {
        options: Options,
        framer: F,
        const Self = @This();
        pub const Connection = Conn;
        pub const Listener = if (stream) listener.StreamListener(C, F) else listener.DatagramListener(C, F);
        pub const Resolve = candidates.Resolve(C);
        pub const Initiate = ex.Sender(Open(false));
        pub const Listen = ex.Sender(Open(true));

        pub fn resolve(self: Self, context: C, options: candidates.Options) Resolve {
            return candidates.resolve(context, self.options.remote orelse self.options.local, options);
        }
        pub fn initiate(self: Self, context: C, output: *Connection, options: InitiateOptions) Initiate {
            return ex.asSender(Open(false){ .config = self, .context = context, .output = output, .options = options });
        }
        pub fn listen(self: Self, context: C, output: *Listener, options: ListenOptions) Listen {
            return ex.asSender(Open(true){ .config = self, .context = context, .output = output, .options = options });
        }

        fn validate(self: Self, listening: bool, target: Endpoint) !void {
            try self.framer.validate();
            const options = self.options;
            if (options.transport != F.transport or !compatible(options.reliable, stream) or !compatible(options.ordered, stream) or
                !compatible(options.message_boundaries, F != framing.ByteStream)) return error.ConflictingTransportRequirements;
            const is_unix = target == .address and target.address == .unix;
            switch (options.security) {
                .plaintext => {},
                .verified, .tls_client, .tls_server => {
                    if (!stream or is_unix) return error.UnsupportedSecurityTransport;
                    if (listening and options.security != .tls_server) return error.MissingTlsCredentials;
                    if (!listening and options.security == .tls_server) return error.InvalidSecurityRole;
                    if (!tls.available()) return error.TlsUnavailable;
                },
            }
        }

        fn Open(comptime listening: bool) type {
            const Binding = union(enum) { next_remote, bind: ?Address };
            return struct {
                config: Self,
                context: C,
                output: if (listening) *Listener else *Connection,
                options: if (listening) ListenOptions else InitiateOptions,
                pub const Values = Empty;
                const Sender = @This();

                pub fn Operation(comptime R: type) type {
                    const Connect = ex.time.WithOptionalDeadline(C, ex.io.Connect(C));
                    const Handshake = ex.time.WithOptionalDeadline(C, tls.Drive(C));
                    return struct {
                        sender: Sender,
                        receiver: ex.TypedReceiver(Empty, R),
                        child: union {
                            resolver: ex.meta.OperationOf(Resolve, ResolveReceiver),
                            connect: if (!listening) ex.meta.OperationOf(Connect, ConnectReceiver) else void,
                            handshake: if (!listening and has_tls) ex.meta.OperationOf(Handshake, HandshakeReceiver) else void,
                        } = undefined,
                        list: ?candidates.Addresses = null,
                        local_list: if (!listening) ?candidates.Addresses else void = if (!listening) null else {},
                        resolving_local: if (!listening) bool else void = if (!listening) false else {},
                        single: ?Address = null,
                        index: usize = 0,
                        binding_index: if (!listening) usize else void = if (!listening) 0 else {},
                        fd: i32 = -1,
                        encoded: Address.SockAddr = undefined,
                        secure: if (has_tls) ?tls.Context else void = if (has_tls) null else {},
                        session: if (!listening and has_tls) ?tls.Session else void = if (!listening and has_tls) null else {},
                        task: ex.ScheduleTask = .{ .run = tryNext },
                        target: Endpoint = undefined,
                        eligible: bool = false,
                        const Op = @This();

                        pub fn getEnv(self: *Op) ex.EnvOf(R) {
                            return self.receiver.getEnv();
                        }
                        pub fn start(self: *Op) void {
                            if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                            const s = self.sender;
                            const options = s.config.options;
                            self.target = (if (listening) options.local else options.remote) orelse return self.receiver.setError(error.MissingEndpoint);
                            s.config.validate(listening, self.target) catch |err| return self.receiver.setError(err);
                            s.output.reserve() catch |err| return self.receiver.setError(err);
                            if (self.expired()) return self.finish(.{ .err = error.TimedOut });
                            if (comptime has_tls) switch (options.security) {
                                .plaintext => {},
                                .verified => self.secure = tls.Context.client(.{}) catch |err| return self.finish(.{ .err = err }),
                                .tls_client => |client| self.secure = tls.Context.client(client.*) catch |err| return self.finish(.{ .err = err }),
                                .tls_server => |server| self.secure = tls.Context.server(server) catch |err| return self.finish(.{ .err = err }),
                            };
                            if (comptime !listening) if (options.local) |local| {
                                if (local == .name) {
                                    self.resolving_local = true;
                                    return self.resolveTarget(local);
                                }
                            };
                            self.remoteReady();
                        }
                        fn remoteReady(self: *Op) void {
                            if (self.target == .address) {
                                self.single = self.target.address;
                                return self.schedule();
                            }
                            self.resolveTarget(self.target);
                        }
                        fn resolveTarget(self: *Op, target: Endpoint) void {
                            const s = self.sender;
                            const resolve_sender = candidates.resolve(s.context, target, .{ .worker = s.options.worker, .deadline = s.options.deadline });
                            self.child = .{ .resolver = undefined };
                            core.connectChild(&self.child.resolver, resolve_sender, ResolveReceiver{ .op = self });
                            self.child.resolver.start();
                        }
                        fn expired(self: *Op) bool {
                            const deadline = self.sender.options.deadline orelse return false;
                            return ex.time.Instant.now().nanoseconds >= deadline.nanoseconds;
                        }
                        fn schedule(self: *Op) void {
                            (ex.TrampolineScheduler{}).submit(&self.task);
                        }
                        fn tryNext(task: *ex.ScheduleTask) void {
                            const self: *Op = @fieldParentPtr("task", task);
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            if (self.expired()) return self.finish(.{ .err = error.TimedOut });
                            const addresses = if (self.list) |list| list.items else &.{self.single.?};
                            while (self.index < addresses.len) {
                                const address = addresses[self.index];
                                const binding = switch (self.nextBinding(if (listening) null else self.sender.config.options.local, address)) {
                                    .next_remote => continue,
                                    .bind => |local_addr| local_addr,
                                };
                                self.eligible = true;
                                self.encoded = address.encode() catch |err| return self.finish(.{ .err = err });
                                self.openSocket(binding) catch |err| {
                                    self.closeCandidate();
                                    if (fatal(err) or (listening and addresses.len == 1)) return self.finish(.{ .err = err });
                                    continue;
                                };
                                if (comptime listening) return self.promote();
                                return self.connect();
                            }
                            self.finish(.{ .err = if (self.eligible) if (listening) error.AllListenCandidatesFailed else error.AllConnectionCandidatesFailed else error.IncompatibleAddressFamilies });
                        }
                        fn nextBinding(self: *Op, local: ?Endpoint, remote: Address) Binding {
                            if (comptime listening) {
                                self.index += 1;
                                return .{ .bind = null };
                            }
                            const endpoint_value = local orelse {
                                self.index += 1;
                                return .{ .bind = null };
                            };
                            const family: std.meta.Tag(Address) = remote;
                            const options = if (endpoint_value == .name) self.local_list.?.items else &.{endpoint_value.address};
                            while (self.binding_index < options.len) {
                                const address = options[self.binding_index];
                                self.binding_index += 1;
                                if (@as(std.meta.Tag(Address), address) == family) return .{ .bind = address };
                            }
                            self.binding_index = 0;
                            self.index += 1;
                            return .next_remote;
                        }
                        fn openSocket(self: *Op, local: ?Address) !void {
                            const s = self.sender;
                            self.fd = @intCast(try os.checked(linux.socket(self.encoded.storage.family, (if (stream) linux.SOCK.STREAM else linux.SOCK.DGRAM) | linux.SOCK.CLOEXEC, 0)));
                            if (listening) {
                                if (s.options.reuse_address and self.encoded.storage.family != linux.AF.UNIX) try setOption(self.fd, linux.SOL.SOCKET, linux.SO.REUSEADDR);
                                _ = try os.checked(linux.bind(self.fd, self.encoded.ptr(), self.encoded.len));
                                if (stream) _ = try os.checked(linux.listen(self.fd, s.options.backlog));
                            } else if (local) |binding| {
                                var address = try binding.encode();
                                _ = try os.checked(linux.bind(self.fd, address.ptr(), address.len));
                            }
                            if (stream and s.options.tcp_nodelay and self.encoded.storage.family != linux.AF.UNIX)
                                try setOption(self.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY);
                        }
                        fn connect(self: *Op) void {
                            comptime if (listening) unreachable;
                            const s = self.sender;
                            const sender = ex.io.connect(s.context, self.fd, @ptrCast(self.encoded.ptr()), self.encoded.len);
                            self.child = .{ .connect = undefined };
                            core.connectChild(&self.child.connect, ex.time.withOptionalDeadline(s.context, sender, s.options.deadline), ConnectReceiver{ .op = self });
                            self.child.connect.start();
                        }
                        fn connected(self: *Op) void {
                            comptime if (listening) unreachable;
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            if (comptime !has_tls) return self.promote();
                            const secure = self.secure orelse return self.promote();
                            listener.setNonblocking(self.fd) catch |err| return self.finish(.{ .err = err });
                            const s = self.sender;
                            const config = s.config.options.security;
                            const alpn = if (config == .tls_client) config.tls_client.alpn else null;
                            self.session = tls.Session.init(secure, self.fd, self.target, alpn) catch |err| return self.finish(.{ .err = err });
                            const handshake = tls.drive(s.context, &self.session.?, .handshake);
                            self.child = .{ .handshake = undefined };
                            core.connectChild(&self.child.handshake, ex.time.withOptionalDeadline(s.context, handshake, s.options.deadline), HandshakeReceiver{ .op = self });
                            self.child.handshake.start();
                        }
                        fn promote(self: *Op) void {
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            if (self.expired()) return self.finish(.{ .err = error.TimedOut });
                            const s = self.sender;
                            const allocator = self.getEnv().allocator orelse std.heap.page_allocator;
                            if (comptime listening and stream) {
                                const alpn = if (s.config.options.security == .tls_server) s.config.options.security.tls_server.alpn else null;
                                s.output.install(s.context, self.fd, s.config.framer, if (comptime has_tls) self.secure else null, alpn, s.options.handshake_timeout_ns);
                                if (comptime has_tls) self.secure = null;
                            } else {
                                s.output.install(s.context, self.fd, s.config.framer, allocator, if (comptime !listening and has_tls) self.session else null, !listening);
                                if (comptime !listening and has_tls) self.session = null;
                            }
                            self.fd = -1;
                            self.finish(.{ .value = .{} });
                        }
                        fn closeCandidate(self: *Op) void {
                            if (comptime !listening and has_tls) {
                                if (self.session) |*session| session.deinit();
                                self.session = null;
                            }
                            if (self.fd >= 0) os.close(self.fd) catch {};
                            self.fd = -1;
                        }
                        fn finish(self: *Op, result: ex.Completion(Empty)) void {
                            self.closeCandidate();
                            if (comptime has_tls) if (self.secure) |*secure| secure.deinit();
                            if (self.list) |*list| list.deinit();
                            if (comptime !listening) if (self.local_list) |*list| list.deinit();
                            if (result != .value) self.sender.output.abandon();
                            self.receiver.complete(&result);
                        }
                        fn fatal(err: anyerror) bool {
                            return switch (err) {
                                error.TimedOut, error.ContextClosed, error.OutOfMemory, error.SystemResources, error.FileDescriptorQuotaExceeded => true,
                                else => false,
                            };
                        }
                        const ResolveReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) ex.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), values: *const Resolve.Values) void {
                                const addresses = values[0].take() catch unreachable;
                                if (comptime !listening) {
                                    if (self.op.resolving_local) self.op.local_list = addresses else self.op.list = addresses;
                                } else {
                                    self.op.list = addresses;
                                }
                                ex.cleanupOperation(&self.op.child.resolver, Resolved{ .op = self.op, .result = .{ .value = .{} } });
                            }
                            pub fn setError(self: @This(), err: anyerror) void {
                                ex.cleanupOperation(&self.op.child.resolver, Resolved{ .op = self.op, .result = .{ .err = err } });
                            }
                            pub fn setStopped(self: @This()) void {
                                ex.cleanupOperation(&self.op.child.resolver, Resolved{ .op = self.op, .result = .stopped });
                            }
                        };
                        const Resolved = struct {
                            op: *Op,
                            result: ex.Completion(Empty),
                            pub fn run(self: @This()) void {
                                if (self.result != .value) return self.op.finish(self.result);
                                if (comptime !listening) if (self.op.resolving_local) {
                                    self.op.resolving_local = false;
                                    return self.op.remoteReady();
                                };
                                self.op.schedule();
                            }
                        };
                        const ConnectReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) ex.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), _: *const Empty) void {
                                self.retire(.{ .value = .{} });
                            }
                            pub fn setError(self: @This(), err: anyerror) void {
                                self.retire(.{ .err = err });
                            }
                            pub fn setStopped(self: @This()) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: @This(), result: ex.Completion(Empty)) void {
                                ex.cleanupOperation(&self.op.child.connect, Connected{ .op = self.op, .result = result });
                            }
                        };
                        const Connected = struct {
                            op: *Op,
                            result: ex.Completion(Empty),
                            pub fn run(self: @This()) void {
                                switch (self.result) {
                                    .value => self.op.connected(),
                                    .stopped => self.op.finish(.stopped),
                                    .err => |err| {
                                        if (fatal(err)) return self.op.finish(.{ .err = err });
                                        self.op.closeCandidate();
                                        self.op.schedule();
                                    },
                                }
                            }
                        };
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
                            fn retire(self: @This(), result: ex.Completion(Empty)) void {
                                ex.cleanupOperation(&self.op.child.handshake, Handshaken{ .op = self.op, .result = result });
                            }
                        };
                        const Handshaken = struct {
                            op: *Op,
                            result: ex.Completion(Empty),
                            pub fn run(self: @This()) void {
                                if (self.result == .value) self.op.promote() else self.op.finish(self.result);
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

fn setOption(fd: i32, level: i32, option: u32) !void {
    const one: i32 = 1;
    _ = try os.checked(linux.setsockopt(fd, level, option, std.mem.asBytes(&one).ptr, @sizeOf(i32)));
}
