const std = @import("std");
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const resource = @import("../io/resource.zig");
const message = @import("message.zig");
const framing = @import("framing.zig");
const tls = @import("tls.zig");
const owner = @import("owner.zig");
const linux = std.os.linux;
const FromPull = ex.source.FromPull;
const Guarded = ex.source.Guarded;
const PooledSource = @import("pooled_source.zig").PooledSource;
const Address = @import("endpoint.zig").Address;
const Empty = ex.Values(.{});
const Count = ex.Values(.{usize});

// Header (up to 8 bytes for length-prefixed framing) + typical small payload coalescing for TLS writes.
const tls_coalesce_capacity = 4096 + 8;

pub fn Connection(comptime C: type, comptime F: type) type {
    const stream = F.transport == .reliable_stream;
    const has_tls = stream and tls.available();
    const has_pool = stream and C == *ex.IoUring;
    const custom_encoder = stream and @hasDecl(F, "encodeMessage");
    return struct {
        slot: Owner = .{},
        const Self = @This();
        pub const Outgoing = if (custom_encoder) F.Outgoing else []const u8;
        pub const Frame = message.Message(F.Metadata);
        pub const Received = message.Received(F.Metadata);
        const Frames = ex.Values(.{?Frame});
        const Owner = owner.Slot(C, Data);
        pub const Close = Owner.Close;

        const Data = struct {
            config: F,
            allocator: std.mem.Allocator,
            session: if (has_tls) ?tls.Session else void = if (has_tls) null else {},
            coalesce: if (has_tls and F != framing.ByteStream) ?*[tls_coalesce_capacity]u8 else void = if (has_tls and F != framing.ByteStream) null else {},
            reader: std.atomic.Value(bool) = .init(false),
            writer: std.atomic.Value(bool) = .init(false),
            terminal: std.atomic.Value(bool) = .init(false),
            write_closed: if (stream) bool else void = if (stream) false else {},
            outbound: if (stream) ?Outbound else void = if (stream) null else {},
            receive: if (stream) StreamState else std.ArrayList(u8) = if (stream) .{} else .empty,
            connected: bool,
            pending_datagram: if (stream) void else ?Frame = if (stream) {} else null,
            pool: if (has_pool) ?*ex.IoUring.ProvidedBufferPool else void = if (has_pool) null else {},

            pub fn hasSession(self: *const Data) bool {
                return if (comptime has_tls) self.session != null else false;
            }
            fn coalesceBuffer(self: *Data) ?*[tls_coalesce_capacity]u8 {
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
                if (stream) self.receive.buffer.deinit(self.allocator) else self.receive.deinit(self.allocator);
            }
        };

        const Outbound = struct { id: u64, remaining: usize };
        const StreamState = struct {
            decoder: F.Decoder = .{},
            buffer: std.ArrayList(u8) = .empty,
            offset: usize = 0,
            eof: bool = false,
            message_id: u64 = 0,
            fragmenting: bool = false,

            pub fn input(self: *StreamState) []u8 {
                return self.buffer.items[self.offset..];
            }
            fn compact(self: *StreamState, needed: usize) void {
                const pending = self.input();
                if (self.offset != 0 and self.buffer.capacity - self.buffer.items.len < needed) {
                    std.mem.copyForwards(u8, self.buffer.items[0..pending.len], pending);
                    self.buffer.items.len = pending.len;
                    self.offset = 0;
                }
            }
            pub fn appendSpace(self: *StreamState, allocator: std.mem.Allocator, additional: usize) ![]u8 {
                self.compact(additional);
                try self.buffer.ensureUnusedCapacity(allocator, additional);
                return self.buffer.unusedCapacitySlice()[0..additional];
            }
            fn readSpace(self: *StreamState, allocator: std.mem.Allocator, desired: usize) ![]u8 {
                self.compact(desired);
                const available = self.buffer.capacity - self.buffer.items.len;
                // Avoid doubling the receive buffer when plenty of free space remains after compaction.
                if (self.buffer.capacity >= desired and available >= @min(desired, 4096)) {
                    return self.buffer.unusedCapacitySlice()[0..@min(desired, available)];
                }
                try self.buffer.ensureUnusedCapacity(allocator, desired);
                return self.buffer.unusedCapacitySlice()[0..desired];
            }
            fn advance(self: *StreamState, count: usize, end: bool) void {
                self.offset += count;
                self.advanceFrame(end);
                if (self.offset == self.buffer.items.len) {
                    self.buffer.items.len = 0;
                    self.offset = 0;
                }
            }
            fn advanceFrame(self: *StreamState, end: bool) void {
                self.fragmenting = !end;
                if (end) self.message_id +%= 1;
            }
        };

        /// Adopt an already-connected socket descriptor into this owner.
        pub fn adopt(self: *Self, ctx: C, fd: i32, config: F, allocator: std.mem.Allocator) !void {
            try self.slot.reserve();
            self.slot.publish(ctx, fd, .{
                .config = config,
                .allocator = allocator,
                .session = if (comptime has_tls) null else {},
                .connected = true,
            });
        }
        pub fn setReceivePool(self: *Self, pool: ?*ex.IoUring.ProvidedBufferPool) void {
            if (comptime has_pool) self.slot.data.pool = pool;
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
            pub const Receive = Protected(ex.Sender(ReceiveInto));
            pub const Messages = Guarded(if (has_pool) Source else FromPull(Producer));
            pub const MessagesOwned = message.OwnedSource(Messages, F.Metadata);
            pub const MessageSink = struct {
                view: V,
                pub fn push(self: *const @This(), output: if (stream) Outgoing else Frame) Send {
                    return if (stream) self.view.send(output, .{}) else self.view.send(output.payload, output.context);
                }
                pub fn finish(_: *const @This()) ex.Just(.{}) {
                    return ex.just(.{});
                }
            };
            pub const Send = Protected(ex.Sender(Write));
            pub const ShutdownWrite = if (stream) Protected(ex.Sender(ShutdownWriteOp)) else void;
            pub const Message = Frame;
            pub const Received = Self.Received;

            pub fn localEndpoint(self: V) !Address {
                return self.owner.localEndpoint();
            }
            pub fn remoteEndpoint(self: V) !Address {
                return self.owner.slot.peerEndpoint();
            }
            pub fn receive(self: V, storage: []u8, options: message.ReceiveOptions) Receive {
                return resource.guard(self.owner.slot.control(), ex.asSender(ReceiveInto{ .owner = self.owner, .storage = storage, .options = options }));
            }
            pub fn messages(self: V, options: message.ReceiveOptions) Messages {
                return .{ .control = self.owner.slot.control(), .source = if (has_pool) .{ .owner = self.owner, .options = options } else .{ .producer = .{ .owner = self.owner, .options = options } } };
            }
            pub fn messagesOwned(self: V, options: message.ReceiveOptions) MessagesOwned {
                return .{ .source = self.messages(options), .allocator = &self.owner.slot.data.allocator };
            }
            pub fn messageSink(self: V) MessageSink {
                return .{ .view = self };
            }
            pub fn send(self: V, payload: Outgoing, ctx: message.Context) Send {
                return resource.guard(self.owner.slot.control(), ex.asSender(Write{
                    .owner = self.owner,
                    .payload = payload,
                    .message_context = Write.packContext(ctx),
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
            pub const messageSink = CommonView.messageSink;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
            pub fn shutdownWrite(self: View) ShutdownWrite {
                return resource.guard(self.owner.slot.control(), ex.asSender(ShutdownWriteOp{ .owner = self.owner }));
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
            pub const messageSink = CommonView.messageSink;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
            pub const shutdownWrite = StreamView.shutdownWrite;

            pub const Reader = struct {
                view: BytesView,
                pub const ReadSome = Protected(ex.Sender(ReadBytes));
                pub fn readSome(self: Reader, bytes: []u8) ReadSome {
                    return resource.guard(self.view.owner.slot.control(), ex.asSender(ReadBytes{ .owner = self.view.owner, .buffer = bytes }));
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

        const ReadBytes = struct {
            owner: *Self,
            buffer: []u8,
            pub const Values = Count;
            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: ReadBytes,
                    receiver: ex.TypedReceiver(Count, R),
                    child: ex.meta.OperationOf(ex.Sender(Read), *@This()) = undefined,
                    result: Count = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        if (self.sender.buffer.len == 0) return self.setValue(&.{null});
                        core.connectChild(&self.child, ex.asSender(Read{ .owner = self.sender.owner, .options = .{}, .storage = self.sender.buffer }), self);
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
            pub const messageSink = CommonView.messageSink;
            pub const localEndpoint = CommonView.localEndpoint;
            pub const remoteEndpoint = CommonView.remoteEndpoint;
        };

        fn Protected(comptime S: type) type {
            return ex.Sender(resource.Guard(S));
        }

        const Consumed = if (stream) struct {
            decoder: F.Decoder,
            count: usize,
            end: bool,
            direct: bool,

            pub fn commit(self: @This(), state: *StreamState, chunk: ?*[]const u8) void {
                state.decoder = self.decoder;
                if (self.direct) {
                    chunk.?.* = chunk.?.*[self.count..];
                    state.advanceFrame(self.end);
                } else state.advance(self.count, self.end);
            }
        } else void;

        const Producer = struct {
            owner: *Self,
            options: message.ReceiveOptions,
            active: bool = false,
            pending: ?Consumed = null,
            pub fn pull(self: *@This()) ex.Sender(Read) {
                return ex.asSender(Read{ .owner = self.owner, .held = &self.active, .options = self.options, .pending = &self.pending });
            }
            pub fn commitItem(self: *@This()) void {
                const data = &self.owner.slot.data;
                if (stream) self.pending.?.commit(&data.receive, null) else data.pending_datagram = null;
                self.pending = null;
            }
            pub fn finish(self: *@This()) void {
                if (self.active) self.owner.slot.data.reader.store(false, .release);
            }
        };

        const Source = PooledSource(Self, Producer, Read, Consumed);

        const ReceiveInto = struct {
            owner: *Self,
            storage: []u8,
            options: message.ReceiveOptions,
            pub const Values = ex.Values(.{Received});
            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: ReceiveInto,
                    receiver: ex.TypedReceiver(Values, R),
                    child: ex.meta.OperationOf(ex.Sender(Read), *@This()) = undefined,
                    result: Values = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        const s = self.sender;
                        core.connectChild(&self.child, ex.asSender(Read{ .owner = s.owner, .storage = s.storage, .options = s.options }), self);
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

        const Read = struct {
            owner: *Self,
            options: message.ReceiveOptions,
            storage: ?[]u8 = null,
            held: ?*bool = null,
            chunk: ?*[]const u8 = null,
            pending: ?*?Consumed = null,
            pub const Values = Frames;
            pub fn Operation(comptime R: type) type {
                return struct {
                    sender: Read,
                    receiver: ex.TypedReceiver(Frames, R),
                    result: Frames = undefined,
                    acquired: bool = false,
                    direct_output: if (F == framing.ByteStream) bool else void = if (F == framing.ByteStream) false else {},
                    target: []u8 = undefined,
                    address: if (!stream) Address.SockAddr else void = if (!stream) .{} else {},
                    iovec: if (!stream) std.posix.iovec else void = undefined,
                    header: if (!stream) linux.msghdr else void = undefined,
                    child: if (stream) union {
                        recv: ex.meta.OperationOf(ex.io.Recv(C), *Op),
                        secure: if (has_tls) ex.meta.OperationOf(tls.Drive(C), *Op) else void,
                    } else union {
                        datagram: ex.meta.OperationOf(ex.io.RecvMsg(C), *Op),
                    } = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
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
                            const state = &data.receive;
                            var decoder = state.decoder;
                            const pending = state.input();
                            const direct = self.sender.chunk != null and pending.len == 0;
                            const input = if (direct) self.sender.chunk.?.* else pending;
                            const partial = self.sender.options.partial or state.fragmenting;
                            var config = data.config;
                            if (F == framing.ByteStream) if (self.sender.storage) |storage| {
                                if (storage.len == 0) return self.finish(.{ .err = error.MessageBufferTooSmall });
                                config.chunk_bytes = @intCast(@min(config.chunk_bytes, storage.len));
                            };
                            const capacity = if (self.sender.storage) |storage| storage.len else std.math.maxInt(usize);
                            const decode_options: framing.DecodeOptions = .{ .max_fragment = if (partial) capacity else null };
                            const progress = decoder.decode(config, input, decode_options) catch |err| {
                                if (err == error.MessageBufferTooSmall) return self.finish(.{ .err = err });
                                return self.failStream(err);
                            };
                            switch (progress) {
                                .message => |item| {
                                    if (item.consumed > input.len or (item.consumed == 0 and !state.fragmenting))
                                        return self.failStream(error.FramerNoProgress);
                                    var frame: Frame = .{ .payload = item.payload, .metadata = item.metadata };
                                    if (F == framing.ByteStream) frame.context.end_of_message = false;
                                    if ((!item.end_of_message or state.fragmenting) and item.payload.len != 0) {
                                        frame.context.message_id = state.message_id;
                                        frame.context.end_of_message = item.end_of_message;
                                    }
                                    if (self.sender.storage) |storage| {
                                        if (frame.payload.len > storage.len) return self.finish(.{ .err = error.MessageBufferTooSmall });
                                        @memcpy(storage[0..frame.payload.len], frame.payload);
                                        frame.payload = storage[0..frame.payload.len];
                                    }
                                    const consumed: Consumed = .{ .decoder = decoder, .count = item.consumed, .end = item.end_of_message, .direct = direct };
                                    if (self.sender.pending) |pending_item| pending_item.* = consumed else consumed.commit(state, self.sender.chunk);
                                    return self.finish(.{ .value = .{frame} });
                                },
                                .need_input => |needed| if (self.sender.chunk) |chunk| {
                                    if (direct and input.len == 0 or chunk.len == 0) return self.finish(.{ .value = .{null} });
                                    const budget = data.config.limit() -| pending.len;
                                    const raw_count = if (direct) input.len else @min(needed, chunk.len);
                                    const count = @min(raw_count, budget);
                                    if (count == 0) return self.failStream(error.FramerNoProgress);
                                    const output = state.appendSpace(data.allocator, count) catch |err| return self.failStream(err);
                                    @memcpy(output, chunk.*[0..count]);
                                    state.buffer.items.len += count;
                                    chunk.* = chunk.*[count..];
                                    continue;
                                },
                            }
                            if (state.eof) {
                                decoder.eof(input.len) catch |err| return self.failStream(err);
                                return self.finish(.{ .value = .{null} });
                            }
                            const size = @min(config.readSize(), config.limit() -| input.len);
                            if (size == 0) return self.failStream(error.FramerNoProgress);
                            if (F == framing.ByteStream and input.len == 0) {
                                if (self.sender.storage) |storage| {
                                    // Direct zero-copy receive into caller-provided buffer.
                                    self.direct_output = true;
                                    self.target = storage[0..@min(storage.len, size)];
                                } else {
                                    self.direct_output = false;
                                    self.target = state.readSpace(data.allocator, size) catch |err| return self.finish(.{ .err = err });
                                }
                            } else {
                                if (F == framing.ByteStream) self.direct_output = false;
                                self.target = state.readSpace(data.allocator, size) catch |err| return self.finish(.{ .err = err });
                            }
                            const ctx = slot.context();
                            if (comptime has_tls) if (data.session) |*session| {
                                self.child = .{ .secure = undefined };
                                core.connectChild(&self.child.secure, tls.drive(ctx, session, .{ .read = self.target }), self);
                                self.child.secure.start();
                                return;
                            };
                            self.child = .{ .recv = undefined };
                            core.connectChild(&self.child.recv, ex.io.recv(ctx, slot.fd(), self.target, 0), self);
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
                        core.connectChild(&self.child.datagram, ex.io.recvmsg(ctx, fd, &self.header), self);
                        self.child.datagram.start();
                    }
                    pub fn setValue(self: *Op, values: *const Count) void {
                        const count = values[0];
                        if (stream) {
                            const state = &self.sender.owner.slot.data.receive;
                            if (F == framing.ByteStream and self.direct_output) {
                                if (count == 0) {
                                    state.eof = true;
                                    return self.finish(.{ .value = .{null} });
                                }
                                const frame: Frame = .{ .payload = self.target[0..count], .context = .{ .end_of_message = false } };
                                state.advanceFrame(true);
                                return self.finish(.{ .value = .{frame} });
                            }
                            state.eof = count == 0;
                            state.buffer.items.len += count;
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
                    fn finish(self: *Op, completion: ex.Completion(Frames)) void {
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

        const ShutdownWriteOp = if (!stream) void else struct {
            owner: *Self,
            pub const Values = Empty;

            pub fn Operation(comptime R: type) type {
                return struct {
                    owner: *Self,
                    receiver: ex.TypedReceiver(Empty, R),
                    submitted: bool = false,
                    child: union {
                        secure: if (has_tls) ex.meta.OperationOf(tls.Drive(C), TlsReceiver) else void,
                        shutdown: ex.meta.OperationOf(ex.io.Shutdown(C), *Op),
                    } = undefined,
                    const Op = @This();

                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        const slot = &self.owner.slot;
                        const data = &slot.data;
                        if (data.writer.swap(true, .acq_rel)) return self.receiver.setError(error.ResourceBusy);
                        if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                        if (data.terminal.load(.acquire)) return self.finish(.{ .err = error.ConnectionTerminated });
                        if (data.write_closed) return self.finish(.{ .err = error.WriteClosed });
                        if (data.outbound != null) return self.finish(.{ .err = error.IncompleteMessage });
                        if (comptime has_tls) if (data.session) |*session| {
                            self.submitted = true;
                            self.child = .{ .secure = undefined };
                            core.connectChild(&self.child.secure, tls.drive(slot.context(), session, .shutdown), TlsReceiver{ .op = self });
                            self.child.secure.start();
                            return;
                        };
                        self.shutdownSocket();
                    }
                    fn shutdownSocket(self: *Op) void {
                        const slot = &self.owner.slot;
                        self.child = .{ .shutdown = undefined };
                        core.connectChild(&self.child.shutdown, ex.io.shutdown(slot.context(), slot.fd(), linux.SHUT.WR), self);
                        self.child.shutdown.start();
                    }
                    const TlsReceiver = struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) ex.EnvOf(R) {
                            return self.op.getEnv();
                        }
                        pub fn setValue(self: @This(), _: *const Count) void {
                            self.op.shutdownSocket();
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            self.op.finish(.{ .err = err });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.finish(.stopped);
                        }
                    };
                    pub fn setValue(self: *Op, _: *const Empty) void {
                        self.owner.slot.data.write_closed = true;
                        self.finish(.{ .value = .{} });
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.finish(.{ .err = err });
                    }
                    pub fn setStopped(self: *Op) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: *Op, completion: ex.Completion(Empty)) void {
                        const slot = &self.owner.slot;
                        if (completion != .value and self.submitted) slot.data.poison(slot.fd());
                        slot.data.writer.store(false, .release);
                        self.receiver.complete(&completion);
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .owner = self.owner, .receiver = .init(receiver) };
            }
        };

        const Write = struct {
            const compact_context = stream and !custom_encoder;
            const needs_scatter = !stream or F != framing.ByteStream;
            const CompactContext = struct {
                message_id: ?u64 = null,
                total_bytes: ?usize = null,
                end_of_message: bool = true,
                invalid: bool = false,
            };
            const StoredContext = if (compact_context) CompactContext else message.Context;

            owner: *Self,
            payload: Outgoing = undefined,
            message_context: StoredContext = .{},
            pub const Values = Empty;

            fn packContext(ctx: message.Context) StoredContext {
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
                    receiver: ex.TypedReceiver(Empty, R),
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
                        message: ex.meta.OperationOf(ex.io.SendMsg(C), *Op),
                    } else if (F == framing.ByteStream) union {
                        send: ex.meta.OperationOf(ex.io.Send(C), *Op),
                        secure: if (has_tls) ex.meta.OperationOf(tls.Drive(C), *Op) else void,
                    } else union {
                        send: ex.meta.OperationOf(ex.io.Send(C), *Op),
                        secure: if (has_tls) ex.meta.OperationOf(tls.Drive(C), *Op) else void,
                        message: ex.meta.OperationOf(ex.io.SendMsg(C), *Op),
                    } = undefined,
                    const Op = @This();
                    pub fn getEnv(self: *Op) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn start(self: *Op) void {
                        const s = self.sender;
                        const data = &s.owner.slot.data;
                        if (data.writer.swap(true, .acq_rel)) return self.receiver.setError(error.ResourceBusy);
                        if (self.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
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
                    fn prepareFrame(self: *Op, data: *Data) !void {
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
                        if (self.getEnv().stop_token.stopRequested()) return self.setStopped();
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
                            core.connectChild(&self.child.secure, tls.drive(ctx, session, .{ .write = write_slice }), self);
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
                        core.connectChild(&self.child.send, ex.io.send(ctx, slot.fd(), self.buffer, linux.MSG.NOSIGNAL), self);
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
                        core.connectChild(&self.child.message, ex.io.sendmsg(slot.context(), slot.fd(), &self.header), self);
                        self.child.message.start();
                    }
                    pub fn setValue(self: *Op, values: *const Count) void {
                        if (!stream) return self.finish(if (values[0] == self.sender.payload.len) .{ .value = .{} } else .{ .err = error.ShortDatagramWrite });
                        if (values[0] == 0) return self.setError(error.ShortStreamWrite);
                        const count = values[0];
                        if (self.sending_prefix and count > self.buffer.len) {
                            self.sending_prefix = false;
                            self.buffer = self.body()[count - self.buffer.len ..];
                        } else self.buffer = self.buffer[count..];
                        self.sendNext();
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.finish(.{ .err = err });
                    }
                    pub fn setStopped(self: *Op) void {
                        self.finish(.stopped);
                    }
                    fn finish(self: *Op, completion: ex.Completion(Empty)) void {
                        const slot = &self.sender.owner.slot;
                        if (stream and completion != .value and self.submitted) slot.data.poison(slot.fd());
                        slot.data.writer.store(false, .release);
                        self.receiver.complete(&completion);
                    }
                };
            }
            pub fn connectInto(self: Write, out: anytype, receiver: anytype) void {
                out.* = .{ .sender = self, .receiver = .init(receiver) };
            }
        };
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
