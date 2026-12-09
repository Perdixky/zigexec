//! Reactor-owned io_uring provided-buffer ring pool. Register and retire on the reactor thread.
const std = @import("std");
const linux = std.os.linux;
const Ring = linux.IoUring;
const Allocator = std.mem.Allocator;
const os = @import("../../os/linux.zig");
const Context = @import("context.zig");

pub const chunk_size = 16 * 1024;

pub const Slot = struct {
    next: ?u16 = null,
    length: usize,
};

pub const Pool = struct {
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
        if (self.max_borrowed_per_connection != 0) return self.max_borrowed_per_connection;
        return if (self.slots.len >= 4) @min(@as(usize, 16), self.slots.len / 4) else self.slots.len;
    }

    pub fn init(allocator: Allocator, context: *Context, group: u16, count: u16, multi: bool) !Pool {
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
        std.debug.assert(self.private_buffers == 0 and self.borrowed_slots == 0);
        Ring.free_buf_ring(self.context.ring.fd, self.br, @intCast(self.slots.len), self.group);
        self.allocator.free(self.data);
        self.allocator.free(self.slots);
    }

    pub fn buffer(self: *Pool, id: u16) []u8 {
        return self.data[@as(usize, id) * chunk_size ..][0..chunk_size];
    }

    pub fn release(self: *Pool, id: u16) void {
        self.borrowed_slots -= 1;
        Ring.buf_ring_add(self.br, self.buffer(id), id, @intCast(self.slots.len - 1), 0);
        Ring.buf_ring_advance(self.br, 1);
    }
};
