//! Reusable buffer lease and size-classed buffer pool for owned messages.
//! Keeps payload ownership semantics decoupled from allocation strategy:
//! allocator-backed, pool-backed (intrusive free lists with zero metadata
//! allocations), or caller-supplied custom release hooks.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");

const min_class_shift: u6 = 6; // 64 bytes
const class_count: usize = 11; // 64 B .. 64 KiB
const max_pooled_bytes: usize = @as(usize, 1) << (min_class_shift + class_count - 1);
const block_alignment: std.mem.Alignment = .of(*anyopaque);

pub const BufferPool = struct {
    allocator: std.mem.Allocator,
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

    pub fn init(allocator: std.mem.Allocator, options: Options) BufferPool {
        return .{
            .allocator = allocator,
            .max_per_class = options.max_per_class,
            .max_cached_bytes = options.max_cached_bytes,
        };
    }

    pub fn deinit(self: *BufferPool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.heads, &self.cached, 0..) |*head, *count, class_idx| {
            const block_size = classSize(class_idx);
            while (head.*) |node| {
                head.* = node.next;
                const raw: [*]align(block_alignment.toByteUnits()) u8 = @ptrCast(@alignCast(node));
                self.allocator.free(raw[0..block_size]);
            }
            count.* = 0;
        }
        self.cached_bytes = 0;
    }

    pub fn acquire(self: *BufferPool, len: usize) !BufferLease {
        if (len == 0) return .{};
        if (len > max_pooled_bytes) {
            const buf = try self.allocator.alloc(u8, len);
            _ = self.allocations.fetchAdd(1, .monotonic);
            return .{
                .backing = buf,
                .len = len,
                .source = .{ .allocator = self.allocator },
            };
        }
        const class_idx = classIndex(len);
        const block_size = classSize(class_idx);
        self.mutex.lock();
        if (self.heads[class_idx]) |node| {
            self.heads[class_idx] = node.next;
            self.cached[class_idx] -= 1;
            self.cached_bytes -= block_size;
            self.mutex.unlock();
            _ = self.reuses.fetchAdd(1, .monotonic);
            const raw: [*]u8 = @ptrCast(node);
            return .{
                .backing = raw[0..block_size],
                .len = len,
                .source = .{ .pool = self },
            };
        }
        self.mutex.unlock();
        const raw = try self.allocator.alignedAlloc(u8, block_alignment, block_size);
        _ = self.allocations.fetchAdd(1, .monotonic);
        return .{
            .backing = raw,
            .len = len,
            .source = .{ .pool = self },
        };
    }

    pub fn dupe(self: *BufferPool, data: []const u8) !BufferLease {
        var lease = try self.acquire(data.len);
        if (data.len != 0) @memcpy(lease.bytes(), data);
        return lease;
    }

    fn recycle(self: *BufferPool, backing: []u8) void {
        const class_idx = classIndex(backing.len);
        std.debug.assert(backing.len == classSize(class_idx));
        self.mutex.lock();
        if (self.cached[class_idx] < self.max_per_class and backing.len <= self.max_cached_bytes - self.cached_bytes) {
            const node: *Node = @ptrCast(@alignCast(backing.ptr));
            node.next = self.heads[class_idx];
            self.heads[class_idx] = node;
            self.cached[class_idx] += 1;
            self.cached_bytes += backing.len;
            self.mutex.unlock();
            return;
        }
        self.mutex.unlock();
        const aligned: []align(block_alignment.toByteUnits()) u8 = @alignCast(backing);
        self.allocator.free(aligned);
    }

    fn classIndex(len: usize) usize {
        std.debug.assert(len > 0 and len <= max_pooled_bytes);
        const clamped = @max(len, @as(usize, 1) << min_class_shift);
        const ceil_pow2 = std.math.ceilPowerOfTwoAssert(usize, clamped);
        return @ctz(ceil_pow2) - min_class_shift;
    }

    fn classSize(index: usize) usize {
        return @as(usize, 1) << @intCast(min_class_shift + index);
    }
};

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
        pool: *BufferPool,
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

    pub fn dupePool(pool: *BufferPool, data: []const u8) !BufferLease {
        return pool.dupe(data);
    }

    pub fn fromCustom(backing: []u8, len: usize, context: *anyopaque, release_fn: *const fn (*anyopaque, []u8) void) BufferLease {
        std.debug.assert(len <= backing.len);
        return .{
            .backing = backing,
            .len = len,
            .source = .{ .custom = .{ .context = context, .release_fn = release_fn } },
        };
    }

    pub fn bytes(self: BufferLease) []u8 {
        return self.backing[0..self.len];
    }

    pub fn isOwned(self: BufferLease) bool {
        return self.source != .none;
    }

    pub const take = move;

    pub fn move(self: *BufferLease) BufferLease {
        const moved = self.*;
        self.* = .{};
        return moved;
    }

    pub fn release(self: *BufferLease) void {
        const moved = self.move();
        switch (moved.source) {
            .none => {},
            .allocator => |allocator| allocator.free(moved.backing),
            .pool => |pool| pool.recycle(moved.backing),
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
