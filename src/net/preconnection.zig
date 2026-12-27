const std = @import("std");
const fluent = @import("../execution/sender.zig");
const ScheduleTask = @import("../detail/task.zig").Task;
const TrampolineScheduler = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const io = @import("../io/root.zig");
const time = @import("../time/root.zig");
const core = @import("../execution/protocol.zig");
const os = @import("../os/linux.zig");
const candidates = @import("candidates.zig");
const connection = @import("connection.zig");
const framing = @import("framing.zig");
const listener = @import("listener.zig");
const tls = @import("tls.zig");
const linux = std.os.linux;
const Endpoint = candidates.Endpoint;
const Address = candidates.Address;
const Empty = @Tuple(&.{});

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
    deadline: ?time.Instant = null,
    worker: ?*io.Worker = null,
    tcp_nodelay: bool = false,
};
pub const ListenOptions = struct {
    backlog: u31 = 128,
    reuse_address: bool = true,
    worker: ?*io.Worker = null,
    deadline: ?time.Instant = null,
    tcp_nodelay: bool = false,
    handshake_timeout_ns: ?u64 = 10 * std.time.ns_per_s,
};

pub fn preconnection(options: Options, framer: anytype) Preconnection(@TypeOf(framer)) {
    return .{ .options = options, .framer = framer };
}

fn compatible(preference: Preference, present: bool) bool {
    return switch (preference) {
        .require => present,
        .prohibit => !present,
        else => true,
    };
}

pub fn Preconnection(comptime F: type) type {
    const stream = F.transport == .reliable_stream;
    const has_tls = stream and tls.available();
    return struct {
        options: Options,
        framer: F,
        const Self = @This();

        pub fn Connection(comptime C: type) type {
            return connection.Connection(C, F);
        }
        pub fn Listener(comptime C: type) type {
            return if (stream) listener.StreamListener(C, F) else listener.DatagramListener(C, F);
        }
        pub fn ConnectionView(comptime C: type) type {
            return Connection(C).View;
        }
        pub fn ListenerView(comptime C: type) type {
            return Listener(C).View;
        }
        pub fn Resolve(comptime C: type) type {
            return candidates.Resolve(C);
        }
        pub fn Initiate(comptime C: type) type {
            return fluent.Sender(Open(C, false, true));
        }
        pub fn Listen(comptime C: type) type {
            return fluent.Sender(Open(C, true, true));
        }
        pub fn InitiateInto(comptime C: type) type {
            return fluent.Sender(Open(C, false, false));
        }
        pub fn ListenInto(comptime C: type) type {
            return fluent.Sender(Open(C, true, false));
        }

        pub fn resolve(self: Self, context: anytype, options: candidates.Options) Resolve(@TypeOf(context)) {
            return candidates.resolve(context, self.options.remote orelse self.options.local, options);
        }
        /// Resource-owning sender yielding a borrowed ConnectionView; closes asynchronously on cleanup.
        pub fn initiate(self: Self, context: anytype, options: InitiateOptions) Initiate(@TypeOf(context)) {
            return fluent.asSender(Open(@TypeOf(context), false, true){ .config = self, .context = context, .output = {}, .options = options });
        }
        /// Resource-owning sender yielding a borrowed ListenerView; closes asynchronously on cleanup.
        pub fn listen(self: Self, context: anytype, options: ListenOptions) Listen(@TypeOf(context)) {
            return fluent.asSender(Open(@TypeOf(context), true, true){ .config = self, .context = context, .output = {}, .options = options });
        }
        /// Escape hatch: initiate into a caller-managed Connection owner.
        pub fn initiateInto(self: Self, context: anytype, output: *Connection(@TypeOf(context)), options: InitiateOptions) InitiateInto(@TypeOf(context)) {
            return fluent.asSender(Open(@TypeOf(context), false, false){ .config = self, .context = context, .output = output, .options = options });
        }
        /// Escape hatch: listen into a caller-managed Listener owner.
        pub fn listenInto(self: Self, context: anytype, output: *Listener(@TypeOf(context)), options: ListenOptions) ListenInto(@TypeOf(context)) {
            return fluent.asSender(Open(@TypeOf(context), true, false){ .config = self, .context = context, .output = output, .options = options });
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

        fn Open(comptime C: type, comptime listening: bool, comptime owned: bool) type {
            const Owner = if (listening) Listener(C) else Connection(C);
            const View = Owner.View;
            const ResultValues = if (owned) @Tuple(&.{View}) else Empty;
            const Binding = union(enum) { next_remote, bind: ?Address };
            return struct {
                config: Self,
                context: C,
                output: if (owned) void else *Owner,
                options: if (listening) ListenOptions else InitiateOptions,
                pub const Values = ResultValues;
                const Sender = @This();

                pub fn Operation(comptime R: type) type {
                    const ResolveOp = Resolve(C);
                    const Connect = time.WithOptionalDeadline(C, io.Connect(C));
                    const Handshake = time.WithOptionalDeadline(C, tls.Drive(C));
                    return struct {
                        sender: Sender,
                        receiver: core.TypedReceiver(ResultValues, R),
                        owner: if (owned) Owner else void = if (owned) .{} else {},
                        opened: if (owned) bool else void = if (owned) false else {},
                        result: if (owned) ResultValues else void = undefined,
                        close_after: if (owned) core.CleanupContinuation else void = if (owned) .noop else {},
                        pending_result: core.Completion(Empty) = undefined,
                        child: union {
                            resolver: core.OperationOf(ResolveOp, ResolveReceiver),
                            connect: if (!listening) core.OperationOf(Connect, ConnectReceiver) else void,
                            handshake: if (!listening and has_tls) core.OperationOf(Handshake, HandshakeReceiver) else void,
                            close: if (owned) core.OperationOf(Owner.Close, CloseReceiver) else void,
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
                        task: ScheduleTask = .{ .run = tryNext },
                        target: Endpoint = undefined,
                        eligible: bool = false,
                        const Op = @This();

                        fn targetOwner(self: *Op) *Owner {
                            return if (comptime owned) &self.owner else self.sender.output;
                        }
                        pub fn getEnv(self: *Op) core.EnvOf(R) {
                            return self.receiver.getEnv();
                        }
                        pub fn start(self: *Op) void {
                            if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                            const s = self.sender;
                            const options = s.config.options;
                            self.target = (if (listening) options.local else options.remote) orelse return self.receiver.setValue(error.MissingEndpoint);
                            s.config.validate(listening, self.target) catch |err| return self.receiver.setValue(err);
                            if (comptime !owned) {
                                if (comptime listening) {
                                    listener.reserveSlot(s.output) catch |err| return self.receiver.setValue(err);
                                } else {
                                    connection.reserveSlot(s.output) catch |err| return self.receiver.setValue(err);
                                }
                            }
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
                        // Only a locally owned socket requires an asynchronous close.
                        pub const needs_cleanup = owned;
                        pub const reset = if (owned) resetOwned else rewind;
                        fn rewind(self: *Op) void {
                            self.* = .{ .sender = self.sender, .receiver = self.receiver };
                        }
                        fn resetOwned(self: *Op, after: core.CleanupContinuation) void {
                            self.index = 0;
                            self.eligible = false;
                            self.list = null;
                            if (comptime !listening) {
                                self.local_list = null;
                                self.binding_index = 0;
                                self.resolving_local = false;
                            }
                            if (comptime has_tls) self.secure = null;
                            self.deinitAsync(after);
                        }
                        pub fn deinitAsync(self: *Op, continuation: anytype) void {
                            if (comptime !owned) return continuation.run();
                            if (!self.opened) return continuation.run();
                            self.opened = false;
                            self.close_after = core.CleanupContinuation.fromValue(continuation);
                            self.child = .{ .close = undefined };
                            core.connectChild(&self.child.close, self.owner.close(), CloseReceiver{ .op = self });
                            self.child.close.start();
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
                            return time.Instant.now().nanoseconds >= deadline.nanoseconds;
                        }
                        fn schedule(self: *Op) void {
                            (TrampolineScheduler{}).submit(&self.task);
                        }
                        fn tryNext(task: *ScheduleTask) void {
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
                            const sender = io.connect(s.context, self.fd, @ptrCast(self.encoded.ptr()), self.encoded.len);
                            self.child = .{ .connect = undefined };
                            core.connectChild(&self.child.connect, time.withOptionalDeadline(s.context, sender, s.options.deadline), ConnectReceiver{ .op = self });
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
                            core.connectChild(&self.child.handshake, time.withOptionalDeadline(s.context, handshake, s.options.deadline), HandshakeReceiver{ .op = self });
                            self.child.handshake.start();
                        }
                        fn promote(self: *Op) void {
                            if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                            if (self.expired()) return self.finish(.{ .err = error.TimedOut });
                            const s = self.sender;
                            const out_owner = self.targetOwner();
                            if (comptime listening and stream) {
                                listener.installStreamSlot(out_owner, s.context, self.fd, s.config.framer, if (comptime has_tls) self.secure else null, s.options.handshake_timeout_ns);
                                if (comptime has_tls) self.secure = null;
                            } else {
                                const allocator = self.getEnv().getAllocator() catch |err| return self.finish(.{ .err = err });
                                if (comptime listening) {
                                    listener.installDatagramSlot(out_owner, s.context, self.fd, s.config.framer, allocator);
                                } else {
                                    connection.installSlot(out_owner, s.context, self.fd, s.config.framer, allocator, if (comptime has_tls) self.session else null, true);
                                    if (comptime has_tls) self.session = null;
                                }
                            }
                            self.fd = -1;
                            if (comptime owned) {
                                self.opened = true;
                                self.finish(.{ .value = .{self.owner.view()} });
                            } else {
                                self.finish(.{ .value = .{} });
                            }
                        }
                        fn closeCandidate(self: *Op) void {
                            if (comptime !listening and has_tls) {
                                if (self.session) |*session| session.deinit();
                                self.session = null;
                            }
                            if (self.fd >= 0) os.close(self.fd) catch {};
                            self.fd = -1;
                        }
                        fn finish(self: *Op, result: core.Completion(ResultValues)) void {
                            self.closeCandidate();
                            if (comptime has_tls) if (self.secure) |*secure| secure.deinit();
                            if (self.list) |*list| list.deinit();
                            if (comptime !listening) if (self.local_list) |*list| list.deinit();
                            if (comptime !owned) {
                                if (result != .value) {
                                    if (comptime listening) listener.abandonSlot(self.sender.output) else connection.abandonSlot(self.sender.output);
                                }
                            }
                            if (comptime owned) {
                                if (result == .value) {
                                    self.result = result.value;
                                    return self.receiver.setValue(&self.result);
                                }
                            }
                            self.receiver.complete(&result);
                        }
                        fn fatal(err: anyerror) bool {
                            return switch (err) {
                                error.TimedOut, error.ContextClosed, error.OutOfMemory, error.SystemResources, error.FileDescriptorQuotaExceeded => true,
                                else => false,
                            };
                        }
                        const CloseReceiver = if (!owned) void else struct {
                            op: *Op,
                            pub fn getEnv(_: @This()) core.UnstoppableEnv {
                                return .{};
                            }
                            pub fn setValue(self: @This(), _: anyerror!*const Empty) void {
                                const after = self.op.close_after;
                                after.run();
                            }
                            pub fn setStopped(_: @This()) void {
                                unreachable;
                            }
                        };
                        const ResolveReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) core.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), result: anyerror!*const ResolveOp.Values) void {
                                const values = result catch |err| {
                                    self.op.pending_result = .{ .err = err };
                                    core.cleanupOperation(&self.op.child.resolver, core.CleanupContinuation.init(self.op, onResolved));
                                    return;
                                };
                                const addresses = values[0].take() catch unreachable;
                                if (comptime !listening) {
                                    if (self.op.resolving_local) self.op.local_list = addresses else self.op.list = addresses;
                                } else {
                                    self.op.list = addresses;
                                }
                                self.op.pending_result = .{ .value = .{} };
                                core.cleanupOperation(&self.op.child.resolver, core.CleanupContinuation.init(self.op, onResolved));
                            }
                            pub fn setStopped(self: @This()) void {
                                self.op.pending_result = .stopped;
                                core.cleanupOperation(&self.op.child.resolver, core.CleanupContinuation.init(self.op, onResolved));
                            }
                        };
                        fn onResolved(self: *Op) void {
                            if (self.pending_result != .value) return self.finish(switch (self.pending_result) {
                                .err => |err| .{ .err = err },
                                .stopped => .stopped,
                                .value => unreachable,
                            });
                            if (comptime !listening) if (self.resolving_local) {
                                self.resolving_local = false;
                                return self.remoteReady();
                            };
                            self.schedule();
                        }
                        const ConnectReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) core.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), result: anyerror!*const Empty) void {
                                _ = result catch |err| return self.retire(.{ .err = err });
                                self.retire(.{ .value = .{} });
                            }
                            pub fn setStopped(self: @This()) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: @This(), result: core.Completion(Empty)) void {
                                self.op.pending_result = result;
                                core.cleanupOperation(&self.op.child.connect, core.CleanupContinuation.init(self.op, onConnected));
                            }
                        };
                        fn onConnected(self: *Op) void {
                            switch (self.pending_result) {
                                .value => self.connected(),
                                .stopped => self.finish(.stopped),
                                .err => |err| {
                                    if (fatal(err)) return self.finish(.{ .err = err });
                                    self.closeCandidate();
                                    self.schedule();
                                },
                            }
                        }
                        const HandshakeReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) core.EnvOf(R) {
                                return self.op.getEnv();
                            }
                            pub fn setValue(self: @This(), result: anyerror!*const tls.Drive(C).Values) void {
                                _ = result catch |err| return self.retire(.{ .err = err });
                                self.retire(.{ .value = .{} });
                            }
                            pub fn setStopped(self: @This()) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: @This(), result: core.Completion(Empty)) void {
                                self.op.pending_result = result;
                                core.cleanupOperation(&self.op.child.handshake, core.CleanupContinuation.init(self.op, onHandshaken));
                            }
                        };
                        fn onHandshaken(self: *Op) void {
                            switch (self.pending_result) {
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
    };
}

fn setOption(fd: i32, level: i32, option: u32) !void {
    const one: i32 = 1;
    _ = try os.checked(linux.setsockopt(fd, level, option, std.mem.asBytes(&one).ptr, @sizeOf(i32)));
}
