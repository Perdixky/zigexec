//! Reactor-owned io_uring provided-buffer ring pool. Calls from off-reactor
//! threads automatically hop to the reactor thread to register and retire the ring.
const std = @import("std");
const linux = std.os.linux;
const Ring = linux.IoUring;
const Allocator = std.mem.Allocator;
const blocking = @import("../../detail/blocking.zig");
const Task = @import("../../detail/task.zig").Task;
const os = @import("../../os/linux.zig");
const Context = @import("context.zig");

pub const chunk_size = 16 * 1024;

pub const Slot = struct {
    next: ?u16 = null,
    length: usize,
};

pub const Pool = struct {
    /// The pool is returned by value. Bind only when a receiver retains its address.
    pinned: @import("../../detail/move_guard.zig").SharedPin = .unbound,
    br: *align(std.heap.page_size_min) linux.io_uring_buf_ring,
    data: []u8,
    slots: []Slot,
    context: *Context,
    group: u16,
    multishot: bool,
    allocator: Allocator,
    no_buffers: usize = 0,
    borrowed_slots: usize = 0,
    peak_borrowed_slots: usize = 0,
    /// Per-connection multishot queue cap. 0 picks an automatic fair bound so
    /// one slow connection cannot hoard a shared pool and starve healthy peers.
    max_borrowed_per_connection: usize = 0,
    private_buffer_limit: usize = std.math.maxInt(usize),
    private_buffers: usize = 0,

    pub fn perConnectionLimit(self: *const Pool) usize {
        self.pinned.assertUnchangedOrUnbound();
        if (self.max_borrowed_per_connection != 0) return self.max_borrowed_per_connection;
        return if (self.slots.len >= 4) @min(@as(usize, 16), self.slots.len / 4) else self.slots.len;
    }

    pub fn init(allocator: Allocator, context: *Context, group: u16, count: u16, multi: bool) !Pool {
        if (count == 0 or count > 32768 or !std.math.isPowerOfTwo(count)) return error.InvalidBufferCount;
        if (context.isReactorThread()) return initOnReactor(allocator, context, group, count, multi);
        const InitJob = struct {
            task: Task = .{ .run = run },
            allocator: Allocator,
            context: *Context,
            group: u16,
            count: u16,
            multi: bool,
            result: anyerror!Pool = undefined,
            done: std.Io.Event = .unset,
            fn run(task: *Task) void {
                const self: *@This() = @fieldParentPtr("task", task);
                self.result = initOnReactor(self.allocator, self.context, self.group, self.count, self.multi);
                self.done.set(blocking.io);
            }
        };
        var job: InitJob = .{
            .allocator = allocator,
            .context = context,
            .group = group,
            .count = count,
            .multi = multi,
        };
        try context.getScheduler().submit(&job.task);
        job.done.waitUncancelable(blocking.io);
        return job.result;
    }

    fn initOnReactor(allocator: Allocator, context: *Context, group: u16, count: u16, multi: bool) !Pool {
        std.safety.assert(context.isReactorThread());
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
                return os.failure(linux.errno(rc));
            },
            else => |err| return os.failure(err),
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
        self.pinned.assertUnchangedOrUnbound();
        if (self.context.isReactorThread()) return self.deinitOnReactor();
        const DeinitJob = struct {
            task: Task = .{ .run = run },
            pool: *Pool,
            done: std.Io.Event = .unset,
            fn run(task: *Task) void {
                const job: *@This() = @fieldParentPtr("task", task);
                job.pool.deinitOnReactor();
                job.done.set(blocking.io);
            }
        };
        var job: DeinitJob = .{ .pool = self };
        self.context.getScheduler().submit(&job.task) catch {
            self.deinitOnReactor();
            return;
        };
        job.done.waitUncancelable(blocking.io);
    }

    fn deinitOnReactor(self: *Pool) void {
        std.safety.assert(self.private_buffers == 0 and self.borrowed_slots == 0);
        Ring.free_buf_ring(self.context.ring.fd, self.br, @intCast(self.slots.len), self.group);
        self.allocator.free(self.data);
        self.allocator.free(self.slots);
    }

    pub fn buffer(self: *Pool, id: u16) []u8 {
        self.pinned.assertUnchangedOrUnbound();
        return self.data[@as(usize, id) * chunk_size ..][0..chunk_size];
    }

    pub fn release(self: *Pool, id: u16) void {
        const bytes = self.buffer(id);
        self.borrowed_slots -= 1;
        Ring.buf_ring_add(self.br, bytes, id, @intCast(self.slots.len - 1), 0);
        Ring.buf_ring_advance(self.br, 1);
    }
};
