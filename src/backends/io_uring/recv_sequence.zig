//! A reactor-owned sequence of borrowed TCP receive buffers. Register and retire
//! the pool on the reactor. Acknowledgements from other threads are queued back
//! to the reactor before the selected buffer is returned.
const std = @import("std");
const ex = @import("../../root.zig");
const linux = std.os.linux;
const Ring = linux.IoUring;
const Allocator = std.mem.Allocator;
const chunk_size = 16 * 1024;
const Slot = struct {
    next: ?u16 = null,
    length: usize,
};

pub const Pool = struct {
    br: *align(std.heap.page_size_min) linux.io_uring_buf_ring,
    data: []u8,
    slots: []Slot,
    context: *ex.IoUring,
    group: u16,
    multishot: bool,
    allocator: Allocator,
    no_buffers: usize = 0,
    private_buffer_limit: usize = std.math.maxInt(usize),
    private_buffers: usize = 0,

    pub fn init(allocator: Allocator, context: *ex.IoUring, group: u16, count: u16, multi: bool) !Pool {
        if (count == 0 or count > 32768 or !std.math.isPowerOfTwo(count)) return error.InvalidBufferCount;
        std.debug.assert(context.isReactorThread());
        if (context.provided_buffer_ring == .unavailable) return error.OperationNotSupported;
        const slots = try allocator.alloc(Slot, count);
        errdefer allocator.free(slots);
        const data = try allocator.alloc(u8, @as(usize, count) * chunk_size);
        errdefer allocator.free(data);
        // Each FIFO entry owns a whole ID until its last send. BufferGroup.init
        // requests incremental consumption, which can return that ID again sooner.
        const bytes = try std.posix.mmap(null, @as(usize, count) * @sizeOf(linux.io_uring_buf), .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        errdefer std.posix.munmap(bytes);
        const br: *align(std.heap.page_size_min) linux.io_uring_buf_ring = @ptrCast(bytes.ptr);
        const reg = std.mem.zeroInit(linux.io_uring_buf_reg, .{
            .ring_addr = @intFromPtr(br),
            .ring_entries = count,
            .bgid = group,
        });
        const rc = linux.io_uring_register(context.ring.fd, .REGISTER_PBUF_RING, &reg, 1);
        switch (linux.errno(rc)) {
            .SUCCESS => context.provided_buffer_ring = .supported,
            .INVAL, .OPNOTSUPP, .NOSYS => {
                if (context.provided_buffer_ring == .unknown) {
                    context.provided_buffer_ring = .unavailable;
                    return error.OperationNotSupported;
                }
                return @import("../../io/linux.zig").failure(linux.errno(rc));
            },
            else => |err| return @import("../../io/linux.zig").failure(err),
        }
        Ring.buf_ring_init(br);
        for (0..count) |i| {
            const id: u16 = @intCast(i);
            Ring.buf_ring_add(br, data[i * chunk_size ..][0..chunk_size], id, count - 1, id);
        }
        Ring.buf_ring_advance(br, count);
        return .{ .br = br, .slots = slots, .data = data, .allocator = allocator, .context = context, .group = group, .multishot = multi };
    }

    pub fn deinit(self: *Pool) void {
        std.debug.assert(self.private_buffers == 0);
        Ring.free_buf_ring(self.context.ring.fd, self.br, @intCast(self.slots.len), self.group);
        self.allocator.free(self.data);
        self.allocator.free(self.slots);
    }

    fn buffer(self: *Pool, id: u16) []u8 {
        return self.data[@as(usize, id) * chunk_size ..][0..chunk_size];
    }

    fn release(self: *Pool, id: u16) void {
        Ring.buf_ring_add(self.br, self.buffer(id), id, @intCast(self.slots.len - 1), 0);
        Ring.buf_ring_advance(self.br, 1);
    }
};

const StartGuard = @import("../../detail/start_guard.zig").StartGuard;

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
        const Next = @import("../../seq/protocol.zig").NextSender(R, Item);
        return struct {
            const Self = @This();
            source: RecvSequence,
            receiver: R,
            selection: ex.IoUring.Request.BufferSelection,
            rx: ex.IoUring.Request = undefined,
            receiving: bool = false,
            head: ?u16 = null,
            tail: ?u16 = null,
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
            started: StartGuard = .{},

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
                while (self.head) |id| self.pop(id);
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
                if (count == 0 or self.terminal != null) return pool.release(id);
                pool.slots[id] = .{ .length = count };
                if (self.tail) |old| pool.slots[old].next = id else self.head = id;
                self.tail = id;
                if (!self.ack_active) self.offer();
            }

            fn received(ptr: *anyopaque, result: ex.io.Result) void {
                const self: *Self = @ptrCast(@alignCast(ptr));
                self.receiving = false;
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
                    .stopped => self.terminal = result,
                };
                self.advance();
            }

            fn offer(self: *Self) void {
                const pool = self.source.pool;
                const bytes: []const u8 = if (self.head) |id| pool.buffer(id)[0..pool.slots[id].length] else self.private.?[0..self.private_length];
                self.ack_active = true;
                const next = self.receiver.setNext(ex.just(.{bytes}));
                ex.connectInto(&self.ack, next, AckReceiver{ .op = self });
                self.ack.start();
            }

            const AckReceiver = struct {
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
                        (ex.TrampolineScheduler{}).submit(&op.resume_task) catch |err| switch (err) {};
                    } else context.postRetirement(&op.resume_task);
                }
            };

            fn resumeAfterAck(task: *ex.ScheduleTask) void {
                const self: *Self = @fieldParentPtr("resume_task", task);
                if (self.head) |id| self.pop(id) else self.private_length = 0;
                self.ack_active = false;
                if (self.end_after_ack and self.terminal == null)
                    self.end(if (self.receiver.getEnv().stop_token.stopRequested()) .stopped else .{ .value = 0 });
                if (self.end_after_ack or (if (self.terminal) |terminal| terminal == .stopped else false)) self.discard();
                self.advance();
            }

            fn pop(self: *Self, id: u16) void {
                self.head = self.source.pool.slots[id].next;
                if (self.head == null) self.tail = null;
                self.source.pool.release(id);
            }

            fn advance(self: *Self) void {
                if (self.ack_active) return;
                if ((if (self.terminal) |terminal| terminal == .stopped else false)) self.discard();
                if (self.head != null or self.private_length != 0) return self.offer();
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
