//! A size-class allocator and a movable lease for owned message storage.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const min_class_shift: u6 = 6; // 64 bytes
const class_count: usize = 11; // 64 B .. 64 KiB
const max_pooled_bytes: usize = @as(usize, 1) << (min_class_shift + class_count - 1);
const block_alignment: Alignment = .of(*anyopaque);

pub const BufferPool = struct {
    backing_allocator: Allocator,
    max_per_class: usize,
    max_cached_bytes: usize = std.math.maxInt(usize),
    cached_bytes: usize = 0,
    mutex: blocking.Mutex = .{},
    heads: [class_count]?*Node = @splat(null),
    cached: [class_count]usize = @splat(0),
    allocations: std.atomic.Value(usize) = .init(0),
    reuses: std.atomic.Value(usize) = .init(0),

    const Node = struct {
        next: ?*Node,
    };

    pub const Options = struct {
        max_per_class: usize = 64,
        /// Limit the combined capacity of idle blocks across all size classes.
        /// Active leases and allocator overhead are outside this budget.
        max_cached_bytes: usize = std.math.maxInt(usize),
    };

    pub fn init(backing_allocator: Allocator, options: Options) BufferPool {
        return .{
            .backing_allocator = backing_allocator,
            .max_per_class = options.max_per_class,
            .max_cached_bytes = options.max_cached_bytes,
        };
    }

    /// Keep the pool at a stable address until all allocations have been freed.
    /// Concurrent callers require a thread-safe backing allocator.
    pub fn allocator(self: *BufferPool) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    pub fn deinit(self: *BufferPool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.heads, &self.cached, 0..) |*head, *count, class_idx| {
            const block_size = classSize(class_idx);
            while (head.*) |node| {
                head.* = node.next;
                const raw: [*]align(block_alignment.toByteUnits()) u8 = @ptrCast(@alignCast(node));
                self.backing_allocator.free(raw[0..block_size]);
            }
            count.* = 0;
        }
        self.cached_bytes = 0;
    }

    pub fn acquire(self: *BufferPool, len: usize) !BufferLease {
        if (len == 0) return .{};
        const a = self.allocator();
        return .{ .backing = try a.alloc(u8, len), .len = len, .source = .{ .allocator = a } };
    }

    pub fn dupe(self: *BufferPool, data: []const u8) !BufferLease {
        return BufferLease.dupeAllocator(self.allocator(), data);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *BufferPool = @ptrCast(@alignCast(ctx));
        const memory = if (classIndex(len, alignment)) |idx| blk: {
            const size = classSize(idx);
            self.mutex.lock();
            if (self.heads[idx]) |node| {
                self.heads[idx] = node.next;
                self.cached[idx] -= 1;
                self.cached_bytes -= size;
                self.mutex.unlock();
                _ = self.reuses.fetchAdd(1, .monotonic);
                return @ptrCast(node);
            }
            self.mutex.unlock();
            break :blk self.backing_allocator.rawAlloc(size, block_alignment, ra) orelse return null;
        } else self.backing_allocator.rawAlloc(len, alignment, ra) orelse return null;
        _ = self.allocations.fetchAdd(1, .monotonic);
        return memory;
    }

    // free reconstructs the backing allocation from the last requested length.
    // Never change classes in place, including transitions to or from bypass.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        const idx = classIndex(memory.len, alignment);
        if (idx != classIndex(len, alignment)) return false;
        if (idx != null) return true;
        const self: *BufferPool = @ptrCast(@alignCast(ctx));
        return self.backing_allocator.rawResize(memory, alignment, len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
        const idx = classIndex(memory.len, alignment);
        if (idx != classIndex(len, alignment)) return null;
        if (idx != null) return memory.ptr;
        const self: *BufferPool = @ptrCast(@alignCast(ctx));
        return self.backing_allocator.rawRemap(memory, alignment, len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const self: *BufferPool = @ptrCast(@alignCast(ctx));
        const idx = classIndex(memory.len, alignment) orelse
            return self.backing_allocator.rawFree(memory, alignment, ra);
        const size = classSize(idx);
        self.mutex.lock();
        if (self.cached[idx] < self.max_per_class and size <= self.max_cached_bytes - self.cached_bytes) {
            const node: *Node = @ptrCast(@alignCast(memory.ptr));
            node.next = self.heads[idx];
            self.heads[idx] = node;
            self.cached[idx] += 1;
            self.cached_bytes += size;
            self.mutex.unlock();
            return;
        }
        self.mutex.unlock();
        self.backing_allocator.rawFree(memory.ptr[0..size], block_alignment, ra);
    }

    fn classIndex(len: usize, alignment: Alignment) ?usize {
        if (len > max_pooled_bytes or alignment.compare(.gt, block_alignment)) return null;
        const clamped = @max(len, @as(usize, 1) << min_class_shift);
        const ceil_pow2 = std.math.ceilPowerOfTwoAssert(usize, clamped);
        return @ctz(ceil_pow2) - min_class_shift;
    }

    fn classSize(index: usize) usize {
        return @as(usize, 1) << @intCast(min_class_shift + index);
    }
};

test "BufferPool supports the standard allocator contract" {
    var pool = BufferPool.init(std.testing.allocator, .{});
    defer pool.deinit();
    const a = pool.allocator();
    try std.heap.testAllocator(a);
    try std.heap.testAllocatorAligned(a);
    try std.heap.testAllocatorLargeAlignment(a);
    try std.heap.testAllocatorAlignedShrink(a);
}

test "BufferPool preserves the backing class across resize, remap and free" {
    const t = std.testing;
    var pool = BufferPool.init(t.allocator, .{ .max_per_class = 1 });
    defer pool.deinit();
    const a = pool.allocator();
    var bytes = try a.alloc(u8, 7);
    bytes[0] = 42;
    try t.expect(a.resize(bytes, 64));
    bytes = bytes.ptr[0..64];
    try t.expect(!a.resize(bytes, 65));
    bytes = a.remap(bytes, 1) orelse return error.ExpectedInPlaceRemap;
    try t.expectEqual(42, bytes[0]);
    try t.expect(a.remap(bytes, 65) == null);
    a.free(bytes);
    try t.expectEqual(64, pool.cached_bytes);

    var lease = try pool.acquire(31);
    try t.expectEqual(1, pool.reuses.load(.monotonic));
    try t.expectEqual(31, lease.bytes().len);
    lease.release();
    const aligned = try a.alignedAlloc(u8, .@"64", 31);
    a.free(aligned);
    const big = try a.alloc(u8, max_pooled_bytes + 1);
    try t.expect(!a.resize(big, max_pooled_bytes));
    try t.expect(a.remap(big, max_pooled_bytes) == null);
    a.free(big);
    try t.expectEqual(64, pool.cached_bytes);
    try t.expectEqual(3, pool.allocations.load(.monotonic));
}

test "BufferPool bounds total idle capacity across size classes" {
    const t = std.testing;
    var pool = BufferPool.init(t.allocator, .{ .max_cached_bytes = 128 });
    defer pool.deinit();
    var a = try pool.acquire(1);
    var b = try pool.acquire(65);
    a.release();
    b.release();
    try t.expectEqual(64, pool.cached_bytes);
    a = try pool.acquire(64);
    try t.expectEqual(0, pool.cached_bytes);
    b = try pool.acquire(128);
    b.release();
    a.release();
    try t.expectEqual(128, pool.cached_bytes);
    try t.expectEqual(3, pool.allocations.load(.monotonic));
    try t.expectEqual(1, pool.reuses.load(.monotonic));
}

pub const BufferLease = struct {
    pub const channel_owned = true;
    pub const deinit = release;

    guard: @import("../detail/move_guard.zig").MoveGuard = .init(.live),
    backing: []u8 = "",
    len: usize = 0,
    source: Source = .none,

    pub const Custom = struct {
        context: *anyopaque,
        release_fn: *const fn (*anyopaque, []u8) void,
    };

    pub const Source = union(enum) {
        none,
        allocator: std.mem.Allocator,
        custom: Custom,
    };

    pub fn dupeAllocator(allocator: std.mem.Allocator, data: []const u8) !BufferLease {
        if (data.len == 0) return .{};
        const storage = try allocator.dupe(u8, data);
        return .{
            .backing = storage,
            .len = data.len,
            .source = .{ .allocator = allocator },
        };
    }

    pub fn fromCustom(backing: []u8, len: usize, context: *anyopaque, release_fn: *const fn (*anyopaque, []u8) void) BufferLease {
        std.safety.assert(len <= backing.len);
        return .{
            .backing = backing,
            .len = len,
            .source = .{ .custom = .{ .context = context, .release_fn = release_fn } },
        };
    }

    pub fn assertLive(self: *const BufferLease) void {
        self.guard.assertEql(.live);
    }

    pub fn bytes(self: BufferLease) []u8 {
        self.assertLive();
        return self.backing[0..self.len];
    }

    pub fn isOwned(self: BufferLease) bool {
        return self.source != .none;
    }

    pub const take = move;

    pub fn move(self: *BufferLease) BufferLease {
        self.assertLive();
        const moved = self.*;
        self.* = .{ .guard = .init(.moved) };
        return moved;
    }

    pub fn release(self: *BufferLease) void {
        if (self.source == .none) return;
        const moved = self.*;
        self.* = .{ .guard = .init(.released) };
        switch (moved.source) {
            .none => {},
            .allocator => |allocator| allocator.free(moved.backing),
            .custom => |custom| custom.release_fn(custom.context, moved.backing),
        }
    }
};

test "BufferPool recycles buffers without steady-state allocations" {
    const t = std.testing;
    var pool = BufferPool.init(t.allocator, .{ .max_per_class = 4 });
    defer pool.deinit();

    var a = try pool.dupe("hello world");
    try t.expectEqualStrings("hello world", a.bytes());
    try t.expectEqual(1, pool.allocations.load(.monotonic));
    a.release();

    var b = try pool.dupe("second payload");
    try t.expectEqualStrings("second payload", b.bytes());
    try t.expectEqual(1, pool.allocations.load(.monotonic));
    try t.expectEqual(1, pool.reuses.load(.monotonic));
    b.release();

    // Oversized buffer (> 64 KiB) falls back to allocator cleanly.
    const big_src = try t.allocator.alloc(u8, 70 * 1024);
    defer t.allocator.free(big_src);
    @memset(big_src, 0x5A);
    var big = try pool.dupe(big_src);
    defer big.release();
    try t.expectEqual(big_src.len, big.bytes().len);
    try t.expectEqual(@as(u8, 0x5A), big.bytes()[big.bytes().len - 1]);
}
