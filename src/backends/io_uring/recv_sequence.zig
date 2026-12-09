//! A reactor-owned sequence of borrowed TCP receive buffers. Acknowledgements from
//! other threads are queued back to the reactor before the selected buffer is returned.
const std = @import("std");
const ex = @import("../../root.zig");
const StartGuard = @import("../../detail/start_guard.zig").StartGuard;
const buffer_pool = @import("buffer_pool.zig");
const Request = @import("request.zig");

pub const Pool = buffer_pool.Pool;
const chunk_size = buffer_pool.chunk_size;

pub const RecvSequence = struct {
    pool: *Pool,
    fd: i32,

    /// The slice is valid through the next sender's completion and cleanup.
    pub const Item = ex.Just(.{[]const u8});

    const SequenceMethods = @import("../../seq/methods.zig").Methods(@This());
    pub const TransformEach = SequenceMethods.TransformEach;
    pub const transformEach = SequenceMethods.transformEach;
    pub const IgnoreAllValues = SequenceMethods.IgnoreAllValues;
    pub const ignoreAllValues = SequenceMethods.ignoreAllValues;

    pub fn subscribeInto(self: RecvSequence, out: anytype, receiver: anytype) void {
        const checked: *Subscription(@TypeOf(receiver)) = out;
        checked.* = .{
            .source = self,
            .receiver = receiver,
            .selection = .{ .group = self.pool.group, .multishot = self.pool.multishot, .on_buffer = @TypeOf(out.*).selected },
        };
    }

    pub fn Subscription(comptime R: type) type {
        const Receiver = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
        const preserves_bytes = @hasDecl(Receiver, "preserveBytes");
        const Next = @import("../../seq/protocol.zig").NextSender(R, Item);
        return struct {
            const Self = @This();
            source: RecvSequence,
            receiver: R,
            selection: Request.BufferSelection,
            rx: Request = undefined,
            receiving: bool = false,
            head: ?u16 = null,
            tail: ?u16 = null,
            queued_slots: usize = 0,
            paused_backpressure: bool = false,
            overflow: std.ArrayList(u8) = .empty,
            overflow_offset: usize = 0,
            offering: enum(u8) { none, slot, overflow, private } = .none,
            offered_overflow_len: usize = 0,
            ack: ex.Connection(Next, AckReceiver) = undefined,
            ack_active: bool = false,
            terminal: ?ex.io.Result = null,
            need_private: bool = false,
            private: ?[]u8 = null,
            private_length: usize = 0,
            resume_task: ex.ScheduleTask = .{ .run = resumeAfterAck },
            launch_task: ex.ScheduleTask = .{ .run = launch },
            stop_task: ex.ScheduleTask = .{ .run = stopOnReactor },
            stop_callback: ex.StopCallbackFor(R) = .{},
            stop_queued: std.atomic.Value(bool) = .init(false),
            end_after_ack: bool = false,
            preserve: bool = false,
            started: StartGuard = .{},

            fn isStopped(self: *const Self) bool {
                return if (self.terminal) |terminal| terminal == .stopped else false;
            }

            pub fn start(self: *Self) void {
                self.started.begin();
                const context = self.source.pool.context;
                if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                context.pinRetirement() catch |err| return self.receiver.setError(err);
                if (context.isReactorThread()) launch(&self.launch_task) else context.postRetirement(&self.launch_task);
            }

            fn launch(task: *ex.ScheduleTask) void {
                const self: *Self = @fieldParentPtr("launch_task", task);
                const token = self.receiver.getEnv().stop_token;
                self.stop_callback.init(token, self, cancel);
                if (token.stopRequested()) return self.finish(.stopped);
                self.receive(self.source.pool.context.multishot_recv == .unavailable and self.selection.multishot);
            }

            fn cancel(ptr: *anyopaque) void {
                const self: *Self = @ptrCast(@alignCast(ptr));
                self.stop_queued.store(true, .release);
                self.source.pool.context.postRetirement(&self.stop_task);
            }

            fn stopOnReactor(task: *ex.ScheduleTask) void {
                const self: *Self = @fieldParentPtr("stop_task", task);
                self.stop_queued.store(false, .release);
                self.preserve = true;
                self.end(.stopped);
                self.advance();
            }

            fn end(self: *Self, result: ex.io.Result) void {
                self.terminal = result;
                // The head buffer remains borrowed until its acknowledgement.
                if (!self.ack_active) self.discard();
                if (self.receiving) self.source.pool.context.cancel(&self.rx);
            }

            fn discard(self: *Self) void {
                const pool = self.source.pool;
                while (self.head) |id| {
                    if (self.preserve and preserves_bytes) self.receiver.preserveBytes(pool.buffer(id)[0..pool.slots[id].length]);
                    self.pop(id);
                }
                if (self.overflow.items.len > self.overflow_offset) {
                    if (self.preserve and preserves_bytes)
                        self.receiver.preserveBytes(self.overflow.items[self.overflow_offset..]);
                    self.overflow.items.len = 0;
                    self.overflow_offset = 0;
                }
                if (self.private_length != 0 and self.preserve and preserves_bytes) self.receiver.preserveBytes(self.private.?[0..self.private_length]);
                self.private_length = 0;
            }

            fn receive(self: *Self, private: bool) void {
                const pool = self.source.pool;
                if (private and self.private == null) {
                    if (pool.private_buffers == pool.private_buffer_limit) return self.finish(.{ .err = error.NoBuffers });
                    self.private = pool.allocator.alloc(u8, chunk_size) catch |err| return self.finish(.{ .err = err });
                    pool.private_buffers += 1;
                }
                self.selection.multishot = pool.multishot and pool.context.multishot_recv != .unavailable;
                self.rx = .{
                    .description = .{ .recv = .{ .fd = self.source.fd, .buffer = if (private) self.private.? else &.{}, .flags = 0 } },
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
                    if (self.preserve and preserves_bytes and !self.ack_active) {
                        self.receiver.preserveBytes(pool.buffer(id)[0..count]);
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
                    // On OOM, fall through and retain the slot directly so no bytes are lost.
                    if (self.overflow.appendSlice(pool.allocator, pool.buffer(id)[0..count])) |_| {
                        pool.release(id);
                        if (!self.ack_active) self.offer();
                        return;
                    } else |_| {}
                }
                pool.slots[id] = .{ .length = count };
                if (self.tail) |old| pool.slots[old].next = id else self.head = id;
                self.tail = id;
                self.queued_slots += 1;
                if (self.selection.multishot and self.receiving and !self.paused_backpressure and self.terminal == null and self.queued_slots >= limit) {
                    self.paused_backpressure = true;
                    pool.context.cancel(&self.rx);
                }
                if (!self.ack_active) self.offer();
            }

            fn received(ptr: *anyopaque, result: ex.io.Result) void {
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
                        } else self.terminal = result;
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
                    self.offering = .slot;
                    break :blk pool.buffer(id)[0..pool.slots[id].length];
                } else if (self.overflow.items.len > self.overflow_offset) blk: {
                    self.offering = .overflow;
                    const remaining = self.overflow.items[self.overflow_offset..];
                    const n = @min(remaining.len, chunk_size);
                    self.offered_overflow_len = n;
                    break :blk remaining[0..n];
                } else blk: {
                    self.offering = .private;
                    break :blk self.private.?[0..self.private_length];
                };
                self.ack_active = true;
                const next = self.receiver.setNext(ex.just(.{bytes}));
                ex.connectInto(&self.ack, next, AckReceiver{ .op = self });
                self.ack.start();
            }

            const AckReceiver = struct {
                pub const defers_cleanup = true;
                op: *Self,
                pub fn getEnv(self: @This()) ex.EnvOf(R) {
                    return self.op.receiver.getEnv();
                }
                pub fn setValue(self: @This(), _: *const ex.Values(.{})) void {
                    self.retire(false);
                }
                pub fn setStopped(self: @This()) void {
                    self.retire(true);
                }
                pub fn setError(_: @This(), _: anyerror) void {
                    unreachable;
                }
                fn retire(self: @This(), early: bool) void {
                    ex.cleanupOperation(&self.op.ack, Retire{ .op = self.op, .end = early });
                }
            };

            const Retire = struct {
                op: *Self,
                end: bool,
                pub fn run(self: @This()) void {
                    const op = self.op;
                    op.end_after_ack = self.end;
                    const context = op.source.pool.context;
                    if (context.isReactorThread()) {
                        (ex.TrampolineScheduler{}).submit(&op.resume_task);
                    } else context.postRetirement(&op.resume_task);
                }
            };

            fn resumeAfterAck(task: *ex.ScheduleTask) void {
                const self: *Self = @fieldParentPtr("resume_task", task);
                switch (self.offering) {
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
                    .none => unreachable,
                }
                self.offering = .none;
                self.ack_active = false;
                if (self.end_after_ack) {
                    self.preserve = true;
                    if (self.terminal == null) self.end(if (self.receiver.getEnv().stop_token.stopRequested()) .stopped else .{ .value = 0 });
                }
                if (self.end_after_ack or self.isStopped()) self.discard();
                self.advance();
            }

            fn pop(self: *Self, id: u16) void {
                self.head = self.source.pool.slots[id].next;
                if (self.head == null) self.tail = null;
                self.queued_slots -= 1;
                self.source.pool.release(id);
            }

            fn advance(self: *Self) void {
                if (self.ack_active) return;
                if (self.isStopped()) self.discard();
                if (self.head != null or self.overflow.items.len > self.overflow_offset or self.private_length != 0) return self.offer();
                if (self.receiving) return;
                if (self.terminal) |result| return self.finish(result);
                const private = self.need_private or (self.source.pool.multishot and self.source.pool.context.multishot_recv == .unavailable);
                self.need_private = false;
                self.receive(private);
            }

            fn finish(self: *Self, result: ex.io.Result) void {
                self.terminal = result;
                self.stop_callback.deinit();
                if (self.stop_queued.load(.acquire)) return;
                const pool = self.source.pool;
                self.overflow.deinit(pool.allocator);
                if (self.private) |buf| {
                    pool.allocator.free(buf);
                    pool.private_buffers -= 1;
                }
                pool.context.unpinRetirement();
                switch (result) {
                    .value => self.receiver.setValue(&.{}),
                    .err => |err| self.receiver.setError(err),
                    .stopped => self.receiver.setStopped(),
                }
            }
        };
    }
};
