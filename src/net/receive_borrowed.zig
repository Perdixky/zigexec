//! Transfer one frame per start. Pool deliveries stay local to the read.
//! The receiver owns the frame and its backing storage.
const Task = @import("../detail/task.zig").Task;
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const fluent = @import("../execution/sender.zig");
const resource = @import("../io/resource.zig");
const IoUring = @import("../backends/io_uring/context.zig");
const message = @import("message.zig");

pub fn Receive(comptime Owner: type, comptime Rx: type, comptime has_pool: bool) type {
    return struct {
        owner: *Owner,
        options: message.ReceiveOptions,
        const Self = @This();
        pub const Values = @Tuple(&.{Owner.OwnedReceive});

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .spec = self, .receiver = .init(receiver) };
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                spec: Self,
                receiver: receivers.Receiver(Values, R),
                acquired: bool = false,
                read: operation_contract.ChildOf(resource.Guard(fluent.Sender(Rx.Read)), *Op) = undefined,
                pool: if (has_pool) ?Pool else void = if (has_pool) null else {},
                raw: if (has_pool) operation_contract.ChildOf(resource.Guard(IoUring.RecvLoop.Run(*Pool)), *Pool) else void = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }

                pub fn start(self: *Op) void {
                    const slot = &self.spec.owner.slot;
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (!self.acquired) {
                        if (!slot.control().acquire()) return self.receiver.setValue(error.ResourceClosed);
                        const pooled = has_pool and slot.data.pool != null and !slot.data.hasSession();
                        if (has_pool and pooled and slot.data.pool.?.context != slot.context()) {
                            slot.control().drop();
                            return self.receiver.setValue(error.BufferPoolContextMismatch);
                        }
                        if (slot.data.reader.swap(true, .acq_rel)) {
                            slot.control().drop();
                            return self.receiver.setValue(error.ResourceBusy);
                        }
                        self.acquired = true;
                        if (has_pool and pooled) self.pool = .{ .op = self };
                        const read = fluent.asSender(Rx.Read{
                            .owner = self.spec.owner,
                            .options = self.spec.options,
                            .chunk = if (has_pool and self.pool != null) &self.pool.?.bytes else null,
                        });
                        // For selected buffers only the kernel request needs a
                        // cancellation guard. Decoding an offered chunk is local.
                        receivers.connectChild(&self.read, resource.guard(if (pooled) null else slot.control(), read), self);
                    }
                    if (slot.control().stop.token().stopRequested()) return self.receiver.setStopped();
                    self.read.start();
                }

                pub fn setValue(self: *Op, outcome: anyerror!Rx.Read.Values) void {
                    const values = outcome catch |err| return self.receiver.setValue(err);
                    if (has_pool and values[0] == null) {
                        if (self.pool) |*pool| return pool.needInput();
                    }
                    self.deliver(values[0]);
                }

                fn deliver(self: *Op, frame: ?Owner.Frame) void {
                    const item = self.detach(frame) catch |err| return self.receiver.setValue(err);
                    self.receiver.setValue(.{item});
                }

                fn detach(self: *Op, frame: ?Owner.Frame) !Owner.OwnedReceive {
                    var item = frame orelse return .{};
                    var lease: message.BufferLease = .{};
                    const data = &self.spec.owner.slot.data;
                    if (item.payload.len == 0) {
                        item.payload = "";
                    } else {
                        // An exhausted cursor or a datagram can give away its
                        // entire allocation. A suffix or provided buffer stays
                        // with the reader, so copy just the delivered payload.
                        const stream = comptime @hasField(@TypeOf(data.receive), "buffer");
                        const buffer = if (stream) &data.receive.buffer else &data.receive;
                        const backing = buffer.allocatedSlice();
                        const offset = if (backing.len == 0) 0 else @intFromPtr(item.payload.ptr) -% @intFromPtr(backing.ptr);
                        if ((!stream or buffer.items.len == 0) and offset < backing.len and item.payload.len <= backing.len - offset) {
                            lease = .{ .backing = backing, .len = backing.len, .source = .{ .allocator = data.allocator } };
                            buffer.* = .empty;
                        } else {
                            const allocator = self.getEnv().allocator orelse data.allocator;
                            lease = try message.BufferLease.dupeAllocator(allocator, item.payload);
                            item.payload = lease.bytes();
                        }
                    }
                    return .{ .event = Owner.Received.fromFrame(item), .lease = lease };
                }

                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }

                pub fn reset(self: *Op) void {
                    if (!self.acquired) return;
                    lifetime.resetOperation(&self.read);
                }

                pub fn deinit(self: *Op) if (has_pool) Release else void {
                    if (has_pool) return .{ .op = self };
                    if (self.acquired) self.release();
                }

                fn release(self: *Op) void {
                    const slot = &self.spec.owner.slot;
                    self.acquired = false;
                    slot.data.reader.store(false, .release);
                    slot.control().drop();
                }

                const Release = struct {
                    op: *Op,
                    pub const Values = @Tuple(&.{});
                    pub fn connectInto(self: Release, out: anytype, target: anytype) void {
                        out.* = .{ .op = self.op, .target = .init(target) };
                    }
                    pub fn Operation(comptime Target: type) type {
                        return struct {
                            op: *Op,
                            target: receivers.Receiver(Release.Values, Target),
                            drained: Task = .{ .run = finish },
                            pub fn start(self: *@This()) void {
                                if (!self.op.acquired) return self.target.setValue(.{});
                                if (self.op.pool) |*pool| {
                                    if (pool.return_buffer) |job| {
                                        pool.preserveBytes(pool.bytes);
                                        pool.drained = &self.drained;
                                        return job.run(job);
                                    }
                                }
                                finish(&self.drained);
                            }
                            fn finish(task: *Task) void {
                                const self: *@This() = @fieldParentPtr("drained", task);
                                self.op.release();
                                self.target.setValue(.{});
                            }
                        };
                    }
                };

                // Hold one delivery across successive pulls. A partial frame
                // spills into the cursor before requesting another buffer.
                const Pool = struct {
                    op: *Op,
                    env: receiver_contract.EnvOf(R) = undefined,
                    bytes: []const u8 = "",
                    return_buffer: ?*Task = null,
                    drained: ?*Task = null,

                    pub fn getEnv(self: *Pool) receiver_contract.EnvOf(R) {
                        return self.env;
                    }

                    fn needInput(self: *Pool) void {
                        if (self.return_buffer) |return_buffer| {
                            self.return_buffer = null;
                            return return_buffer.run(return_buffer);
                        }
                        const slot = &self.op.spec.owner.slot;
                        if (slot.data.receive.eof) return self.op.deliver(null);
                        const source = IoUring.RecvLoop{ .pool = slot.data.pool.?, .fd = slot.fd(), .fixed_file = slot.fixedIndex() };
                        // The kernel loop can outlive this pull and query its
                        // environment while draining the last buffer. Leave
                        // the caller's cancellation slot free between pulls.
                        self.env = self.op.getEnv().withCancelSlot(null);
                        receivers.connectChild(&self.op.raw, resource.guard(slot.control(), source.run(self)), self);
                        self.op.raw.start();
                    }

                    pub fn onBytes(self: *Pool, bytes: []const u8) Delivery {
                        self.bytes = bytes;
                        return .{ .pool = self };
                    }

                    const Delivery = struct {
                        pool: *Pool,
                        pub const Values = @Tuple(&.{bool});
                        pub fn connectInto(self: Delivery, out: anytype, receiver: anytype) void {
                            out.* = .{ .pool = self.pool, .receiver = .init(receiver) };
                        }
                        pub fn Operation(comptime D: type) type {
                            return struct {
                                pool: *Pool,
                                receiver: receivers.Receiver(Delivery.Values, D),
                                task: Task = .{ .run = returnBuffer },
                                pub fn start(self: *@This()) void {
                                    self.pool.return_buffer = &self.task;
                                    const op = self.pool.op;
                                    lifetime.resetOperation(&op.read);
                                    op.read.start();
                                }
                                fn returnBuffer(task: *Task) void {
                                    const self: *@This() = @fieldParentPtr("task", task);
                                    self.receiver.setValue(.{self.pool.drained != null});
                                }
                            };
                        }
                    };

                    pub fn preserveBytes(self: *Pool, bytes: []const u8) void {
                        const slot = &self.op.spec.owner.slot;
                        const data = &slot.data;
                        if (bytes.len == 0 or data.terminal.load(.acquire)) return;
                        const limit = data.config.limit() +| (64 * 1024);
                        if (bytes.len > limit -| data.receive.input().len) return self.fail(error.ReceiveBacklogExceeded);
                        const dest = data.receive.appendSpace(data.allocator, bytes.len) catch |err| return self.fail(err);
                        @memcpy(dest, bytes);
                        data.receive.buffer.items.len += bytes.len;
                    }

                    // Cleanup cannot change a delivered completion. Keep the
                    // failure for the next reader instead of silently losing input.
                    fn fail(self: *Pool, err: anyerror) void {
                        const slot = &self.op.spec.owner.slot;
                        slot.data.receive_failure = err;
                        slot.data.poison(slot.fd());
                    }

                    pub fn setValue(self: *Pool, outcome: anyerror!@Tuple(&.{})) void {
                        if (self.drained) |job| return job.run(job);
                        _ = outcome catch |err| return self.op.receiver.setValue(err);
                        const slot = &self.op.spec.owner.slot;
                        const cursor = &slot.data.receive;
                        cursor.eof = true;
                        cursor.decoder.eof(cursor.input().len) catch |err| {
                            slot.data.poison(slot.fd());
                            return self.op.receiver.setValue(err);
                        };
                        self.op.deliver(null);
                    }

                    pub fn setStopped(self: *Pool) void {
                        if (self.drained) |job| return job.run(job);
                        self.op.receiver.setStopped();
                    }
                };
            };
        }
    };
}
