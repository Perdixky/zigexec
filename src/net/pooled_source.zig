//! Bridges io_uring provided-buffer receives into framed stream messages while
//! falling back cleanly to the plain Pull(Producer) path when no pool is active
//! or when TLS owns socket ciphertext reads.
const std = @import("std");
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const message = @import("message.zig");
const Pull = @import("../seq/pull.zig").Pull;
const Empty = ex.Values(.{});

pub fn PooledSource(comptime Owner: type, comptime Producer: type, comptime Read: type, comptime Consumed: type) type {
    return struct {
        owner: *Owner,
        options: message.ReceiveOptions,
        pub const Item = Pull(Producer).Item;
        const Self = @This();

        pub fn Subscription(comptime R: type) type {
            return struct {
                const Op = @This();
                source: Self,
                receiver: R,
                active: union { plain: Pull(Producer).Subscription(R), selected: Selected } = undefined,

                pub fn start(self: *Op) void {
                    const slot = &self.source.owner.slot;
                    const data = &slot.data;
                    if (data.pool == null or data.hasSession()) {
                        const sequence: Pull(Producer) = .{ .producer = .{ .owner = self.source.owner, .options = self.source.options } };
                        self.active = .{ .plain = undefined };
                        sequence.subscribeInto(&self.active.plain, self.receiver);
                        return self.active.plain.start();
                    }
                    if (data.pool.?.context != slot.context()) return self.receiver.setError(error.BufferPoolContextMismatch);
                    if (data.reader.swap(true, .acq_rel)) return self.receiver.setError(error.ResourceBusy);
                    self.active = .{ .selected = .{ .parent = self } };
                    self.active.selected.start();
                }

                const Selected = struct {
                    parent: *Op,
                    initial: ex.meta.OperationOf(ex.Sender(DecodeChunk), InitialReceiver) = undefined,
                    raw_sub: ex.IoUring.RecvSequence.Subscription(RawReceiver) = undefined,
                    early: bool = false,
                    failure: ?anyerror = null,

                    fn start(self: *Selected) void {
                        core.connectChild(&self.initial, self.chunk(""), InitialReceiver{ .op = self });
                        self.initial.start();
                    }
                    fn chunk(self: *Selected, bytes: []const u8) ex.Sender(DecodeChunk) {
                        return ex.asSender(DecodeChunk{ .op = self, .bytes = bytes });
                    }
                    fn keep(self: *Selected, bytes: []const u8) void {
                        if (bytes.len == 0 or self.failure != null) return;
                        const slot = &self.parent.source.owner.slot;
                        const data = &slot.data;
                        const state = &data.receive;
                        // Bytes may already have been consumed by the kernel while the
                        // application held an item. Preserve them in FIFO order within
                        // one bounded spill budget so a later receive can resume.
                        const limit = data.config.limit() +| (64 * 1024);
                        if (bytes.len > limit -| state.input().len) return self.fail(error.ReceiveBacklogExceeded);
                        const dest = state.appendSpace(data.allocator, bytes.len) catch |err| return self.fail(err);
                        @memcpy(dest, bytes);
                        state.buffer.items.len += bytes.len;
                    }
                    fn fail(self: *Selected, err: anyerror) void {
                        const slot = &self.parent.source.owner.slot;
                        slot.data.poison(slot.fd());
                        self.failure = err;
                    }
                    fn finish(self: *Selected, result: ex.Completion(Empty)) void {
                        const parent = self.parent;
                        parent.source.owner.slot.data.reader.store(false, .release);
                        if (self.failure) |err| return parent.receiver.setError(err);
                        switch (result) {
                            .value => parent.receiver.setValue(&.{}),
                            .err => |err| parent.receiver.setError(err),
                            .stopped => parent.receiver.setStopped(),
                        }
                    }
                    const InitialReceiver = struct {
                        op: *Selected,
                        pub fn getEnv(self: @This()) ex.EnvOf(R) {
                            return self.op.parent.receiver.getEnv();
                        }
                        pub fn setValue(self: @This(), _: *const Empty) void {
                            const op = self.op;
                            if (op.early) return op.finish(.{ .value = .{} });
                            const slot = &op.parent.source.owner.slot;
                            if (slot.data.receive.eof) return (RawReceiver{ .op = op }).setValue(&.{});
                            const sequence: ex.IoUring.RecvSequence = .{ .pool = slot.data.pool.?, .fd = slot.fd() };
                            sequence.subscribeInto(&op.raw_sub, RawReceiver{ .op = op });
                            op.raw_sub.start();
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            self.op.finish(.{ .err = err });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.finish(if (self.getEnv().stop_token.stopRequested()) .stopped else .{ .value = .{} });
                        }
                    };
                    const RawReceiver = struct {
                        op: *Selected,
                        pub fn getEnv(self: @This()) ex.EnvOf(R) {
                            return self.op.parent.receiver.getEnv();
                        }
                        pub const Next = ex.Sender(DecodeChunk);
                        pub fn setNext(self: @This(), bytes: ex.IoUring.RecvSequence.Item) Next {
                            return self.op.chunk(bytes.inner.payload[0]);
                        }
                        pub fn preserveBytes(self: @This(), bytes: []const u8) void {
                            self.op.keep(bytes);
                        }
                        pub fn setValue(self: @This(), _: *const Empty) void {
                            const op = self.op;
                            const state = &op.parent.source.owner.slot.data.receive;
                            if (!op.early) {
                                state.eof = true;
                                state.decoder.eof(state.input().len) catch |err| op.fail(err);
                            }
                            op.finish(.{ .value = .{} });
                        }
                        pub fn setError(self: @This(), err: anyerror) void {
                            if (err != error.NoBuffers) self.op.fail(err);
                            self.op.finish(.{ .err = err });
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.finish(.stopped);
                        }
                    };
                };

                const DecodeChunk = struct {
                    op: *Selected,
                    bytes: []const u8,
                    pub const Values = Empty;
                    pub const can_error = false;

                    const ChunkProducer = struct {
                        op: *Selected,
                        bytes: []const u8,
                        pending: ?Consumed = null,
                        pub fn pull(self: *@This()) ex.Sender(Read) {
                            const source = self.op.parent.source;
                            return ex.asSender(Read{ .owner = source.owner, .options = source.options, .chunk = &self.bytes, .pending = &self.pending });
                        }
                        pub fn commitItem(self: *@This()) void {
                            self.pending.?.commit(&self.op.parent.source.owner.slot.data.receive, &self.bytes);
                            self.pending = null;
                        }
                        pub fn earlyEnd(self: *@This()) void {
                            self.op.early = true;
                        }
                        pub fn finish(self: *@This()) void {
                            self.op.keep(self.bytes);
                        }
                    };
                    pub fn Operation(comptime A: type) type {
                        return struct {
                            sub: Pull(ChunkProducer).Subscription(Forward) = undefined,
                            pub fn start(self: *@This()) void {
                                self.sub.start();
                            }

                            const Forward = struct {
                                op: *Selected,
                                ack: ex.TypedReceiver(Empty, A),
                                pub const Next = @import("../seq/protocol.zig").NextSender(R, Item);
                                pub fn getEnv(self: @This()) ex.EnvOf(A) {
                                    return self.ack.getEnv();
                                }
                                pub fn setNext(self: @This(), item: Item) Next {
                                    return self.op.parent.receiver.setNext(item);
                                }
                                pub fn setValue(self: @This(), values: *const Empty) void {
                                    if (self.op.early or self.op.failure != null) self.ack.setStopped() else self.ack.setValue(values);
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.op.fail(err);
                                    self.ack.setStopped();
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.op.early = true;
                                    self.ack.setStopped();
                                }
                            };
                        };
                    }
                    pub fn connectInto(self: DecodeChunk, out: anytype, receiver: anytype) void {
                        const sequence: Pull(ChunkProducer) = .{ .producer = .{ .op = self.op, .bytes = self.bytes } };
                        sequence.subscribeInto(&out.sub, Operation(@TypeOf(receiver)).Forward{ .op = self.op, .ack = .init(receiver) });
                    }
                };
            };
        }
        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .source = self, .receiver = receiver };
        }
    };
}
