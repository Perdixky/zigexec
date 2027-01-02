//! OpenSSL session over the same nonblocking socket and readiness senders as
//! the transport. Only this layer reads TLS ciphertext from the socket.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const wait = @import("../sync/wait_queue.zig");
const fluent = @import("../execution/sender.zig");
const io = @import("../io/root.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const receivers = @import("../execution/receiver.zig");
const os = @import("../os/linux.zig");
const endpoint = @import("endpoint.zig");
const linux = std.os.linux;
const enabled = @import("zigexec_options").tls;
const ssl = if (enabled) @import("openssl") else struct {};

/// Paths and ALPN protocol bytes are borrowed from the configuration provider.
pub const Client = struct {
    ca_file: ?[:0]const u8 = null,
    alpn: ?[]const u8 = null,
};
pub const Server = struct {
    certificate: [:0]const u8,
    private_key: [:0]const u8,
    alpn: ?[]const u8 = null,
};
pub const Security = union(enum) {
    verified,
    plaintext,
    tls_client: *const Client,
    tls_server: *const Server,
};

const AlpnBox = struct {
    len: u8,
    bytes: [255]u8 = undefined,
};

const SharedContext = struct {
    handle: *anyopaque,
    alpn: ?AlpnBox = null,
    refs: std.atomic.Value(usize) = .init(1),
};

pub const Context = struct {
    state: if (enabled) *SharedContext else void = undefined,

    fn init() !Context {
        if (comptime !enabled) return error.TlsUnavailable;
        const handle = ssl.SSL_CTX_new(ssl.TLS_method()) orelse return error.TlsUnavailable;
        errdefer ssl.SSL_CTX_free(handle);
        if (ssl.SSL_CTX_set_min_proto_version(handle, ssl.TLS1_2_VERSION) != 1) return error.TlsUnavailable;
        _ = ssl.SSL_CTX_set_options(handle, ssl.zigexec_ssl_op_no_renegotiation());
        const state = std.heap.c_allocator.create(SharedContext) catch return error.OutOfMemory;
        state.* = .{ .handle = handle };
        return .{ .state = state };
    }

    pub fn client(config: Client) !Context {
        if (comptime !enabled) return error.TlsUnavailable;
        try validateAlpn(config.alpn);
        var self = try init();
        errdefer self.deinit();
        const handle: *ssl.SSL_CTX = @ptrCast(self.state.handle);
        ssl.SSL_CTX_set_verify(handle, ssl.SSL_VERIFY_PEER, null);
        if (config.ca_file) |file| {
            if (ssl.SSL_CTX_load_verify_locations(handle, file.ptr, null) != 1) return error.TlsTrustConfiguration;
        } else if (ssl.SSL_CTX_set_default_verify_paths(handle) != 1) return error.TlsTrustConfiguration;
        return self;
    }

    pub fn server(config: *const Server) !Context {
        if (comptime !enabled) return error.TlsUnavailable;
        try validateAlpn(config.alpn);
        var self = try init();
        errdefer self.deinit();
        const handle: *ssl.SSL_CTX = @ptrCast(self.state.handle);
        if (ssl.SSL_CTX_use_certificate_chain_file(handle, config.certificate.ptr) != 1 or
            ssl.SSL_CTX_use_PrivateKey_file(handle, config.private_key.ptr, ssl.SSL_FILETYPE_PEM) != 1 or
            ssl.SSL_CTX_check_private_key(handle) != 1) return error.TlsCredentials;
        if (config.alpn) |protocol| {
            self.state.alpn = .{ .len = @intCast(protocol.len) };
            @memcpy(self.state.alpn.?.bytes[0..protocol.len], protocol);
            ssl.SSL_CTX_set_alpn_select_cb(handle, selectAlpn, &self.state.alpn.?);
        }
        return self;
    }

    pub fn retain(self: Context) Context {
        if (comptime enabled) _ = self.state.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn hasAlpn(self: Context) bool {
        return if (comptime enabled) self.state.alpn != null else false;
    }

    pub fn deinit(self: *Context) void {
        if (comptime enabled) {
            if (self.state.refs.fetchSub(1, .acq_rel) == 1) {
                ssl.SSL_CTX_free(@ptrCast(self.state.handle));
                std.heap.c_allocator.destroy(self.state);
            }
        }
    }
};

pub fn available() bool {
    return enabled;
}

fn validateAlpn(alpn: ?[]const u8) !void {
    if (alpn) |name| if (name.len == 0 or name.len > 255) return error.InvalidAlpn;
}

fn selectAlpn(_: ?*ssl.SSL, output: [*c][*c]const u8, length: [*c]u8, input: [*c]const u8, count: c_uint, arg: ?*anyopaque) callconv(.c) c_int {
    const box: *const AlpnBox = @ptrCast(@alignCast(arg.?));
    const protocol = box.bytes[0..box.len];
    var index: usize = 0;
    while (index < count) {
        const n = input[index];
        index += 1;
        if (n > count - index) break;
        if (std.mem.eql(u8, protocol, input[index..][0..n])) {
            output.* = input + index;
            length.* = n;
            return ssl.SSL_TLSEXT_ERR_OK;
        }
        index += n;
    }
    return ssl.SSL_TLSEXT_ERR_ALERT_FATAL;
}

var shared_bio_method_mutex: blocking.Mutex = .{};
var shared_bio_method: std.atomic.Value(?*anyopaque) = .init(null);

fn getBioMethod() !*ssl.BIO_METHOD {
    if (shared_bio_method.load(.acquire)) |ptr| return @ptrCast(@alignCast(ptr));
    shared_bio_method_mutex.lock();
    defer shared_bio_method_mutex.unlock();
    if (shared_bio_method.load(.monotonic)) |ptr| return @ptrCast(@alignCast(ptr));
    const method = ssl.BIO_meth_new(ssl.BIO_TYPE_SOURCE_SINK, "zigexec socket") orelse return error.TlsUnavailable;
    if (ssl.BIO_meth_set_read(method, bioRead) != 1 or
        ssl.BIO_meth_set_write(method, bioWrite) != 1 or
        ssl.BIO_meth_set_ctrl(method, bioControl) != 1)
    {
        ssl.BIO_meth_free(method);
        return error.TlsUnavailable;
    }
    shared_bio_method.store(method, .release);
    return method;
}

threadlocal var bio_error: ?linux.E = null;

fn bioFd(bio: ?*ssl.BIO) i32 {
    // Session is moved by value after init, so the fd itself is encoded as fd + 1.
    return @intCast(@intFromPtr(ssl.BIO_get_data(bio)) - 1);
}

fn bioIo(comptime write: bool, bio: ?*ssl.BIO, buffer: anytype, length: c_int) c_int {
    ssl.BIO_clear_retry_flags(bio);
    if (length <= 0) return 0;
    const fd = bioFd(bio);
    const count: usize = @intCast(length);
    while (true) {
        const result = if (write)
            linux.sendto(fd, buffer, count, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0)
        else
            linux.recvfrom(fd, buffer, count, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .AGAIN => {
                if (write) ssl.BIO_set_retry_write(bio) else ssl.BIO_set_retry_read(bio);
                return -1;
            },
            else => |err| {
                bio_error = err;
                return -1;
            },
        }
    }
}
fn bioRead(bio: ?*ssl.BIO, buffer: [*c]u8, length: c_int) callconv(.c) c_int {
    return bioIo(false, bio, buffer, length);
}
fn bioWrite(bio: ?*ssl.BIO, buffer: [*c]const u8, length: c_int) callconv(.c) c_int {
    return bioIo(true, bio, buffer, length);
}
fn bioControl(_: ?*ssl.BIO, command: c_int, _: c_long, _: ?*anyopaque) callconv(.c) c_long {
    return if (command == ssl.BIO_CTRL_FLUSH) 1 else 0;
}

pub const Session = struct {
    // Keep the ALPN callback data alive even after the listener is closed.
    context: Context,
    handle: *anyopaque,
    mutex: blocking.Mutex = .{},
    write_locked: bool = false,
    terminated: bool = false,
    waiters: wait.Queue = .{},
    fd: i32,
    verify_peer: bool,
    require_alpn: bool,

    pub fn init(context: Context, fd: i32, peer: ?endpoint.Endpoint, alpn: ?[]const u8) !Session {
        if (comptime !enabled) return error.TlsUnavailable;
        const method = try getBioMethod();
        const handle = ssl.SSL_new(@ptrCast(context.state.handle)) orelse return error.TlsUnavailable;
        errdefer ssl.SSL_free(handle);
        const bio = ssl.BIO_new(method) orelse return error.TlsUnavailable;
        ssl.BIO_set_data(bio, @ptrFromInt(@as(usize, @intCast(fd)) + 1));
        ssl.BIO_set_init(bio, 1);
        ssl.SSL_set_bio(handle, bio, bio);
        _ = ssl.SSL_set_mode(handle, ssl.SSL_MODE_ENABLE_PARTIAL_WRITE | ssl.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
        if (peer) |target| {
            ssl.SSL_set_connect_state(handle);
            const parameters = ssl.SSL_get0_param(handle) orelse return error.TlsIdentityConfiguration;
            switch (target) {
                .name => |name| {
                    var hostname: [254:0]u8 = @splat(0);
                    @memcpy(hostname[0..name.len], name.hostname());
                    if (setX509Host(parameters, hostname[0..name.len]) != 1 or ssl.SSL_set_tlsext_host_name(handle, &hostname) != 1)
                        return error.TlsIdentityConfiguration;
                },
                .address => |address| {
                    const ip: []const u8 = switch (address) {
                        .ipv4 => |*value| &value.address,
                        .ipv6 => |*value| &value.address,
                        .unix => return error.InvalidSecurityConfiguration,
                    };
                    if (ssl.X509_VERIFY_PARAM_set1_ip(parameters, ip.ptr, ip.len) != 1) return error.TlsIdentityConfiguration;
                },
            }
            if (alpn) |protocol| {
                var encoded: [256]u8 = undefined;
                encoded[0] = @intCast(protocol.len);
                @memcpy(encoded[1..][0..protocol.len], protocol);
                if (ssl.SSL_set_alpn_protos(handle, &encoded, @intCast(protocol.len + 1)) != 0) return error.InvalidAlpn;
            }
        } else ssl.SSL_set_accept_state(handle);
        const require_alpn = if (peer != null) alpn != null else context.hasAlpn();
        return .{ .context = context.retain(), .handle = handle, .fd = fd, .verify_peer = peer != null, .require_alpn = require_alpn };
    }

    pub fn deinit(self: *Session) void {
        if (comptime enabled) ssl.SSL_free(@ptrCast(self.handle));
        self.context.deinit();
    }

    fn drainWaitersLocked(self: *Session) wait.Batch {
        var batch: wait.Batch = .{};
        while (self.waiters.pop()) |node| batch.add(node, .success);
        return batch;
    }

    fn stepLocked(self: *Session, action: Action) !Step {
        if (comptime !enabled) return error.TlsUnavailable;
        const handle: *ssl.SSL = @ptrCast(self.handle);
        ssl.ERR_clear_error();
        bio_error = null;
        var count: usize = 0;
        const result = switch (action) {
            .handshake => ssl.SSL_do_handshake(handle),
            .read => |buffer| ssl.SSL_read_ex(handle, buffer.ptr, buffer.len, &count),
            .write => |buffer| ssl.SSL_write_ex(handle, buffer.ptr, buffer.len, &count),
            .shutdown => ssl.SSL_shutdown(handle),
        };
        if (result == 1 or (action == .shutdown and result == 0)) {
            if (action == .handshake and self.require_alpn) {
                var selected: [*c]const u8 = null;
                var length: c_uint = 0;
                ssl.SSL_get0_alpn_selected(handle, &selected, &length);
                if (length == 0) return error.TlsAlpn;
            }
            return .{ .done = count };
        }
        const failure = ssl.SSL_get_error(handle, result);
        return switch (failure) {
            ssl.SSL_ERROR_WANT_READ => .read,
            ssl.SSL_ERROR_WANT_WRITE => .write,
            ssl.SSL_ERROR_ZERO_RETURN => if (action == .read) .{ .done = 0 } else error.TlsPeerClosed,
            else => blk: {
                if (self.verify_peer and ssl.SSL_get_verify_result(handle) != ssl.X509_V_OK) break :blk error.TlsVerification;
                if (bio_error) |err| break :blk os.failure(err);
                const code = ssl.ERR_peek_last_error();
                if (ssl.ERR_GET_LIB(code) == ssl.ERR_LIB_SSL) {
                    const reason = ssl.ERR_GET_REASON(code);
                    if (reason == ssl.SSL_R_UNEXPECTED_EOF_WHILE_READING) break :blk error.TlsTruncated;
                    if (reason == ssl.SSL_R_TLSV1_ALERT_NO_APPLICATION_PROTOCOL or reason == ssl.SSL_R_NO_APPLICATION_PROTOCOL) break :blk error.TlsAlpn;
                }
                break :blk if (action == .handshake) error.TlsHandshake else error.TlsTransport;
            },
        };
    }
};

fn setX509Host(parameters: *ssl.X509_VERIFY_PARAM, hostname: []const u8) c_int {
    _ = ssl.X509_VERIFY_PARAM_set_hostflags(parameters, ssl.X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
    return ssl.X509_VERIFY_PARAM_set1_host(parameters, hostname.ptr, hostname.len);
}

pub const Action = union(enum) { handshake, read: []u8, write: []const u8, shutdown };
const Step = union(enum) { done: usize, read, write };

pub fn Drive(comptime C: type) type {
    return fluent.Sender(Driver(C));
}

pub fn drive(context: anytype, session: *Session, action: Action) Drive(@TypeOf(context)) {
    return fluent.asSender(Driver(@TypeOf(context)){ .context = context, .session = session, .action = action });
}

fn Driver(comptime C: type) type {
    return struct {
        context: C,
        session: *Session,
        action: Action,
        const Self = @This();
        pub const Values = @Tuple(&.{usize});

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: receivers.Receiver(Values, R),
                poll: operation_contract.ChildOf(io.Poll(C), *Op) = undefined,
                holds_write: bool = false,
                canceled: bool = false,
                stop_cb: receivers.StopCallbackFor(R) = .{},
                waiter: wait.Node = .{ .complete = resumeFromWait },
                const Op = @This();

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.attempt();
                }
                fn attempt(self: *Op) void {
                    const token = self.getEnv().stop_token;
                    if (token.stopRequested()) return self.finishStopped();
                    const s = self.sender;
                    const session = s.session;
                    session.mutex.lock();
                    if (session.terminated) {
                        const wake = self.releaseWriteLocked(session);
                        session.mutex.unlock();
                        wake.run();
                        return self.receiver.setValue(error.ConnectionTerminated);
                    }
                    if (!self.holds_write and session.write_locked) {
                        session.mutex.unlock();
                        self.canceled = false;
                        self.stop_cb.init(token, self, cancelWait);
                        session.mutex.lock();
                        if (self.canceled) {
                            session.mutex.unlock();
                            self.stop_cb.deinit();
                            return self.receiver.setStopped();
                        }
                        if (session.terminated) {
                            session.mutex.unlock();
                            self.stop_cb.deinit();
                            return self.receiver.setValue(error.ConnectionTerminated);
                        }
                        if (session.write_locked) {
                            session.waiters.append(&self.waiter);
                            session.mutex.unlock();
                            return;
                        }
                        session.mutex.unlock();
                        self.stop_cb.deinit();
                        return self.attempt();
                    }
                    const step_result = session.stepLocked(s.action);
                    if (step_result) |outcome| {
                        switch (outcome) {
                            .done => |count| {
                                const wake = self.releaseWriteLocked(session);
                                session.mutex.unlock();
                                wake.run();
                                self.receiver.setValue(.{count});
                            },
                            .read, .write => {
                                const needs_write_lock = (s.action == .write or s.action == .shutdown or outcome == .write);
                                var wake: wait.Batch = .{};
                                if (needs_write_lock) {
                                    session.write_locked = true;
                                    self.holds_write = true;
                                } else {
                                    wake = self.releaseWriteLocked(session);
                                }
                                session.mutex.unlock();
                                wake.run();
                                const readiness = if (outcome == .read) io.readable(s.context, session.fd) else io.writable(s.context, session.fd);
                                receivers.connectChild(&self.poll, readiness, self);
                                self.poll.start();
                            },
                        }
                    } else |err| {
                        // OpenSSL forbids further I/O on an SSL object after a fatal error.
                        session.terminated = true;
                        const wake = self.releaseWriteLocked(session);
                        session.mutex.unlock();
                        wake.run();
                        self.receiver.setValue(err);
                    }
                }
                fn releaseWriteLocked(self: *Op, session: *Session) wait.Batch {
                    if (!self.holds_write) return .{};
                    self.holds_write = false;
                    session.write_locked = false;
                    return session.drainWaitersLocked();
                }
                fn abortWrite(self: *Op) void {
                    if (!self.holds_write) return;
                    const session = self.sender.session;
                    session.mutex.lock();
                    // An interrupted WANT_WRITE leaves an unfinished record in OpenSSL:
                    // terminate the session BEFORE waking any parked reader/writer.
                    session.terminated = true;
                    const wake = self.releaseWriteLocked(session);
                    session.mutex.unlock();
                    wake.run();
                }
                fn resumeFromWait(node: *wait.Node) void {
                    const self: *Op = @fieldParentPtr("waiter", node);
                    self.stop_cb.deinit();
                    if (node.outcome == .stopped or self.canceled) return self.receiver.setStopped();
                    self.attempt();
                }
                fn cancelWait(ptr: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    const session = self.sender.session;
                    var batch: wait.Batch = .{};
                    session.mutex.lock();
                    self.canceled = true;
                    if (self.waiter.queued) {
                        session.waiters.remove(&self.waiter);
                        batch.add(&self.waiter, .stopped);
                    }
                    session.mutex.unlock();
                    batch.run();
                }
                fn finishStopped(self: *Op) void {
                    self.abortWrite();
                    self.receiver.setStopped();
                }
                pub fn setValue(self: *Op, result: anyerror!Values) void {
                    _ = result catch |err| {
                        self.abortWrite();
                        self.receiver.setValue(err);
                        return;
                    };
                    self.attempt();
                }
                pub fn setStopped(self: *Op) void {
                    self.finishStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}
