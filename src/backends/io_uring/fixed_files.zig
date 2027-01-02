//! A slot belongs to one open connection until its last I/O retires. The
//! process can reuse the numeric fd before the close CQE reaches us.
const std = @import("std");
const Context = @import("context.zig");
const Mutex = @import("../../detail/blocking.zig").Mutex;
const Table = @This();

free: []u16 = &.{},
available: usize = 0,
mutex: Mutex = .{},

pub fn init(ctx: *Context, capacity: u16) !Table {
    if (capacity == 0) return .{};
    const slots = try ctx.allocator.alloc(u16, capacity);
    errdefer ctx.allocator.free(slots);
    try ctx.ring.register_files_sparse(capacity);
    for (slots, 0..) |*slot, i| slot.* = @intCast(i);
    return .{ .free = slots, .available = slots.len };
}

pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
    if (self.available != self.free.len) @panic("zigexec: registered connections outlive their io_uring context");
    allocator.free(self.free);
    // The kernel drops the empty table when the ring is destroyed.
}

pub const Registration = struct {
    context: *Context,
    index: u16,

    pub fn release(self: Registration) void {
        const table = &self.context.fixed_files;
        table.mutex.lock();
        defer table.mutex.unlock();
        // Returning a still-registered slot would keep the socket open.
        self.context.ring.register_files_update(self.index, &.{-1}) catch |err|
            std.debug.panic("zigexec: failed to remove registered socket: {s}", .{@errorName(err)});
        table.free[table.available] = self.index;
        table.available += 1;
    }
};

pub fn register(ctx: *Context, fd: i32) ?Registration {
    const table = &ctx.fixed_files;
    if (table.free.len == 0) return null;
    table.mutex.lock();
    defer table.mutex.unlock();
    if (table.available == 0) return null;
    const index = table.free[table.available - 1];
    ctx.ring.register_files_update(index, &.{fd}) catch return null;
    table.available -= 1;
    return .{ .context = ctx, .index = index };
}
