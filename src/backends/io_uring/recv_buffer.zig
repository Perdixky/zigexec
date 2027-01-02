//! One pull from a provided-buffer receive. Only the reactor mutates the
//! queue. The slice stays valid until the next start or asynchronous cleanup.
const std = @import("std");
const receivers = @import("../../execution/receiver.zig");
const ScheduleTask = @import("../../detail/task.zig").Task;
const io = @import("../../io/root.zig");
const buffer_pool = @import("buffer_pool.zig");
const Request = @import("request.zig");
const chunk_size = buffer_pool.chunk_size;

pub fn Next(comptime C: type) type {
    const preserves_bytes = io.protocol.preservesBytes(C);
    return struct {
        pool: *buffer_pool.Pool,
        fd: i32,
        fixed_file: ?u16 = null,
        handler: *C,
        input_error: *?anyerror,
        const Spec = @This();
        pub const Values = @Tuple(&.{?[]const u8});

        pub fn connectInto(self: Spec, out: anytype, receiver: anytype) void {
            out.* = .{
                .source = self,
                .receiver = .init(receiver),
                .selection = .{ .group = self.pool.group, .multishot = self.pool.multishot, .on_buffer = @TypeOf(out.*).selected },
            };
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                const Self = @This();
                source: Spec,
                pinned: bool = false,
                closing_task: *ScheduleTask = undefined,
                task: ScheduleTask = .{ .run = launch },
                receiver: receivers.Receiver(Values, R),
                selection: Request.BufferSelection,
                rx: Request = undefined,
                receiving: bool = false,
                head: ?u16 = null,
                tail: ?u16 = null,
                queued_slots: usize = 0,
                paused_backpressure: bool = false,
                overflow: std.ArrayList(u8) = .empty,
                overflow_offset: usize = 0,
                // Only a waiting pull can complete. The kernel may still send
                // CQEs while the consumer owns a slice or cleanup is pending.
                phase: enum(u8) { waiting, slot, overflow, private, completed, closing } = .waiting,
                offered_overflow_len: usize = 0,
                overflow_borrow: ?*[chunk_size]u8 = null,
                terminal: ?io.Result = null,
                need_private: bool = false,
                private: ?[]u8 = null,
                private_length: usize = 0,
                stop_task: ScheduleTask = .{ .run = stopOnReactor },
                stop_callback: receivers.StopCallbackFor(R) = .{},
                stop_queued: std.atomic.Value(bool) = .init(false),
                preserve: bool = false,

                pub fn start(self: *Self) void {
                    const context = self.source.pool.context;
                    if (!self.pinned) {
                        context.pinRetirement() catch |err| return self.receiver.setValue(err);
                        self.pinned = true;
                    }
                    if (context.isReactorThread()) self.task.run(&self.task) else context.postRetirement(&self.task);
                }

                fn launch(task: *ScheduleTask) void {
                    const self: *Self = @fieldParentPtr("task", task);
                    self.task.run = pull;
                    const token = self.receiver.getEnv().stop_token;
                    self.stop_callback.init(token, self, cancel);
                    if (token.stopRequested()) self.terminal = .stopped;
                    self.advance();
                }

                fn pull(task: *ScheduleTask) void {
                    const self: *Self = @fieldParentPtr("task", task);
                    self.releaseOffer();
                    self.advance();
                }

                pub fn deinit(self: *Self) Close {
                    return .{ .pull = self };
                }

                // The close operation owns its reactor job until the last
                // receive and stop notification have both drained.
                const Close = struct {
                    pull: *Self,
                    pub const Values = @Tuple(&.{});

                    pub fn connectInto(self: Close, out: anytype, target: anytype) void {
                        out.* = .{ .pull = self.pull, .target = .init(target) };
                    }
                    pub fn Operation(comptime Target: type) type {
                        return struct {
                            pull: *Self,
                            target: receivers.Receiver(Close.Values, Target),
                            task: ScheduleTask = .{ .run = close },

                            pub fn start(self: *@This()) void {
                                if (!self.pull.pinned) return self.target.setValue(.{});
                                const context = self.pull.source.pool.context;
                                if (context.isReactorThread()) close(&self.task) else context.postRetirement(&self.task);
                            }
                            fn close(task: *ScheduleTask) void {
                                const self: *@This() = @fieldParentPtr("task", task);
                                task.run = complete;
                                self.pull.closing_task = task;
                                self.pull.beginClose();
                            }
                            fn complete(task: *ScheduleTask) void {
                                const self: *@This() = @fieldParentPtr("task", task);
                                self.target.setValue(.{});
                            }
                        };
                    }
                };

                fn beginClose(self: *Self) void {
                    if (self.hasOffer()) {
                        self.releaseOffer();
                        self.preserve = true;
                    }
                    self.phase = .closing;
                    self.end(self.terminal orelse .{ .value = 0 });
                    self.advance();
                }

                fn cancel(ptr: *anyopaque) void {
                    const self: *Self = @ptrCast(@alignCast(ptr));
                    self.stop_queued.store(true, .release);
                    self.source.pool.context.postRetirement(&self.stop_task);
                }

                fn stopOnReactor(task: *ScheduleTask) void {
                    const self: *Self = @fieldParentPtr("stop_task", task);
                    self.stop_queued.store(false, .release);
                    self.preserve = true;
                    self.end(.stopped);
                    self.advance();
                }

                fn end(self: *Self, result: io.Result) void {
                    self.terminal = result;
                    // The head buffer remains borrowed until downstream cleanup.
                    if (!self.hasOffer()) self.discard();
                    if (self.receiving) self.source.pool.context.cancel(&self.rx);
                }

                fn discard(self: *Self) void {
                    const pool = self.source.pool;
                    while (self.head) |id| {
                        if (self.preserve and preserves_bytes) self.source.handler.*.preserveBytes(pool.buffer(id)[0..pool.slots[id].length]);
                        self.pop(id);
                    }
                    if (self.overflow.items.len > self.overflow_offset) {
                        if (self.preserve and preserves_bytes)
                            self.source.handler.*.preserveBytes(self.overflow.items[self.overflow_offset..]);
                        self.overflow.items.len = 0;
                        self.overflow_offset = 0;
                    }
                    if (self.private_length != 0 and self.preserve and preserves_bytes) self.source.handler.*.preserveBytes(self.private.?[0..self.private_length]);
                    self.private_length = 0;
                }

                fn failPull(self: *Self, err: anyerror) void {
                    self.phase = .completed;
                    self.receiver.setValue(err);
                }

                fn receive(self: *Self, private: bool) void {
                    const pool = self.source.pool;
                    if (private and self.private == null) {
                        if (pool.private_buffers == pool.private_buffer_limit) return self.failPull(error.NoBuffers);
                        self.private = pool.allocator.alloc(u8, chunk_size) catch |err| return self.failPull(err);
                        pool.private_buffers += 1;
                    }
                    self.selection.multishot = pool.multishot and pool.context.multishot_recv != .unavailable;
                    self.rx = .{
                        .description = .{ .recv = .{
                            .fd = self.source.fd,
                            .fixed_file = self.source.fixed_file,
                            .buffer = if (private) self.private.? else &.{},
                            .flags = 0,
                        } },
                        .context = self,
                        .complete = received,
                        .cancellable = true,
                        .selection = if (private) null else &self.selection,
                    };
                    self.receiving = true;
                    pool.context.submit(&self.rx);
                }

                fn selected(ptr: *anyopaque, id: u16, count: usize) void {
                    const self: *Self = @ptrCast(@alignCast(ptr));
                    const pool = self.source.pool;
                    if (self.selection.multishot) pool.context.multishot_recv = .supported;
                    pool.borrowed_slots += 1;
                    pool.peak_borrowed_slots = @max(pool.peak_borrowed_slots, pool.borrowed_slots);
                    if (count == 0) return pool.release(id);
                    if (self.terminal != null) {
                        if (self.preserve and preserves_bytes and !self.hasOffer()) {
                            self.source.handler.*.preserveBytes(pool.buffer(id)[0..count]);
                            return pool.release(id);
                        }
                        if (!self.preserve or !preserves_bytes) return pool.release(id);
                    }
                    const limit = pool.perConnectionLimit();
                    const has_overflow = self.overflow.items.len > self.overflow_offset;
                    if (self.selection.multishot and (has_overflow or self.queued_slots >= limit)) {
                        if (self.receiving and !self.paused_backpressure and self.terminal == null) {
                            self.paused_backpressure = true;
                            pool.context.cancel(&self.rx);
                        }
                        // Spill in-flight multishot overshoot CQEs out of the shared
                        // pool immediately so a slow connection cannot hoard slots
                        // beyond perConnectionLimit while cancellation is in flight.
                        self.overflow.appendSlice(pool.allocator, pool.buffer(id)[0..count]) catch |err| {
                            pool.release(id);
                            self.source.input_error.* = err;
                            self.end(.{ .err = err });
                            return self.advance();
                        };
                        pool.release(id);
                        self.advance();
                        return;
                    }
                    pool.slots[id] = .{ .length = count };
                    if (self.tail) |old| pool.slots[old].next = id else self.head = id;
                    self.tail = id;
                    self.queued_slots += 1;
                    if (self.selection.multishot and self.receiving and !self.paused_backpressure and self.terminal == null and self.queued_slots >= limit) {
                        self.paused_backpressure = true;
                        pool.context.cancel(&self.rx);
                    }
                    self.advance();
                }

                fn received(ptr: *anyopaque, result: io.Result) void {
                    const self: *Self = @ptrCast(@alignCast(ptr));
                    self.receiving = false;
                    const was_paused = self.paused_backpressure;
                    self.paused_backpressure = false;
                    if (self.terminal != null and self.preserve and preserves_bytes and self.rx.selection == null and result == .value and result.value != 0) {
                        self.private_length = result.value;
                    }
                    if (self.terminal == null) switch (result) {
                        .value => |n| {
                            if (self.rx.selection != null and self.selection.multishot)
                                self.source.pool.context.multishot_recv = .supported;
                            if (n == 0) self.terminal = result else if (self.rx.selection == null) self.private_length = n;
                        },
                        .err => |err| {
                            if (err == error.NoBuffers) {
                                self.source.pool.no_buffers += 1;
                                if (self.selection.multishot) self.source.pool.context.multishot_recv = .supported;
                                self.need_private = true;
                            } else if (self.rx.selection != null and self.selection.multishot and
                                (err == error.OperationNotSupported or
                                    (err == error.InvalidArgument and self.source.pool.context.multishot_recv == .unknown)))
                            {
                                self.source.pool.context.multishot_recv = .unavailable;
                                self.need_private = true;
                            } else {
                                self.terminal = result;
                                self.source.input_error.* = err;
                            }
                        },
                        .stopped => if (!was_paused) {
                            self.terminal = result;
                        },
                    };
                    self.advance();
                }

                fn offer(self: *Self) void {
                    const pool = self.source.pool;
                    const bytes: []const u8 = if (self.head) |id| blk: {
                        self.phase = .slot;
                        break :blk pool.buffer(id)[0..pool.slots[id].length];
                    } else if (self.overflow.items.len > self.overflow_offset) blk: {
                        const remaining = self.overflow.items[self.overflow_offset..];
                        const n = @min(remaining.len, chunk_size);
                        // A late CQE can append to (and reallocate) overflow while
                        // a handler on another thread is using the offered slice.
                        const stable = self.overflow_borrow orelse (pool.allocator.create([chunk_size]u8) catch |err| {
                            self.source.input_error.* = err;
                            self.end(.{ .err = err });
                            return self.advance();
                        });
                        self.overflow_borrow = stable;
                        @memcpy(stable[0..n], remaining[0..n]);
                        self.phase = .overflow;
                        self.offered_overflow_len = n;
                        break :blk stable[0..n];
                    } else blk: {
                        self.phase = .private;
                        break :blk self.private.?[0..self.private_length];
                    };

                    self.receiver.setValue(.{bytes});
                }

                fn hasOffer(self: *const Self) bool {
                    return switch (self.phase) {
                        .slot, .overflow, .private => true,
                        .waiting, .completed, .closing => false,
                    };
                }

                fn releaseOffer(self: *Self) void {
                    switch (self.phase) {
                        .slot => self.pop(self.head.?),
                        .overflow => {
                            self.overflow_offset += self.offered_overflow_len;
                            self.offered_overflow_len = 0;
                            if (self.overflow_offset == self.overflow.items.len) {
                                self.overflow.items.len = 0;
                                self.overflow_offset = 0;
                            }
                        },
                        .private => self.private_length = 0,
                        .waiting, .completed, .closing => unreachable,
                    }
                    self.phase = .waiting;
                }

                fn pop(self: *Self, id: u16) void {
                    self.head = self.source.pool.slots[id].next;
                    if (self.head == null) self.tail = null;
                    self.queued_slots -= 1;
                    self.source.pool.release(id);
                }

                fn advance(self: *Self) void {
                    if (self.phase == .closing) {
                        if (!self.receiving) self.finish();
                        return;
                    }
                    if (self.phase != .waiting) return;
                    if (self.terminal) |result| if (result == .stopped) self.discard();
                    if (self.head != null or self.overflow.items.len > self.overflow_offset or self.private_length != 0) return self.offer();
                    if (self.receiving) return;
                    if (self.terminal) |result| {
                        self.phase = .completed;
                        return switch (result) {
                            .value => self.receiver.setValue(.{null}),
                            .err => |err| self.receiver.setValue(err),
                            .stopped => self.receiver.setStopped(),
                        };
                    }
                    const private = self.need_private or (self.source.pool.multishot and self.source.pool.context.multishot_recv == .unavailable);
                    self.need_private = false;
                    self.receive(private);
                }

                fn finish(self: *Self) void {
                    self.stop_callback.deinit();
                    if (self.stop_queued.load(.acquire)) return;
                    const pool = self.source.pool;
                    self.overflow.deinit(pool.allocator);
                    if (self.overflow_borrow) |buf| pool.allocator.destroy(buf);
                    if (self.private) |buf| {
                        pool.allocator.free(buf);
                        pool.private_buffers -= 1;
                    }
                    pool.context.unpinRetirement();
                    self.closing_task.run(self.closing_task);
                }
            };
        }
    };
}
