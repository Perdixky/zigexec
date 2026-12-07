//! Intrusive FIFO semaphore and bounded channels.
const std = @import("std");
const ex = @import("../root.zig");
const wait = @import("wait.zig");

pub const Semaphore = struct {
    mutex: wait.Mutex = .{},
    waiting: wait.Queue = .{},
    available: usize,
    maximum: usize,

    pub fn init(available: usize, maximum: usize) !Semaphore {
        if (maximum == 0 or available > maximum) return error.InvalidPermitCount;
        return .{ .available = available, .maximum = maximum };
    }
    pub const Acquire = ex.Sender(wait.Wait(AcquireSpec));
    pub fn acquire(self: *Semaphore) Acquire {
        return ex.asSender(wait.Wait(AcquireSpec){ .spec = .{ .semaphore = self } });
    }
    pub fn release(self: *Semaphore) !void {
        var batch: wait.Batch = .{};
        self.mutex.lock();
        if (self.waiting.pop()) |node| {
            batch.add(node, .success);
        } else if (self.available == self.maximum) {
            self.mutex.unlock();
            return error.PermitOverflow;
        } else self.available += 1;
        self.mutex.unlock();
        batch.run();
    }

    const AcquireSpec = struct {
        semaphore: *Semaphore,
        pub const Values = ex.Values(.{});
        pub fn mutex(self: @This()) *wait.Mutex {
            return &self.semaphore.mutex;
        }
        pub fn admit(self: @This(), node: *wait.Node, batch: *wait.Batch) void {
            if (self.semaphore.available == 0) return self.semaphore.waiting.append(node);
            self.semaphore.available -= 1;
            batch.add(node, .success);
        }
        pub fn result(_: @This(), _: wait.Outcome) !Values {
            return .{};
        }
    };
};

pub fn Channel(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        slots: []T,
        mutex: wait.Mutex = .{},
        sending: wait.Queue = .{},
        receiving: wait.Queue = .{},
        closed: bool = false,
        head: usize = 0,
        count: usize = 0,
        const Self = @This();

        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            if (capacity == 0) return error.InvalidChannelCapacity;
            return .{ .allocator = allocator, .slots = try allocator.alloc(T, capacity) };
        }
        /// Drain values and retire operations before destroying the channel.
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.sending.head == null and self.receiving.head == null and self.count == 0);
            self.allocator.free(self.slots);
        }
        pub const Send = ex.Sender(wait.Wait(SendSpec));
        pub fn send(self: *Self, value: T) Send {
            return ex.asSender(wait.Wait(SendSpec){ .spec = .{ .channel = self, .entry = .{ .value = value } } });
        }
        pub const Receive = ex.Sender(wait.Wait(ReceiveSpec));
        pub fn receive(self: *Self) Receive {
            return ex.asSender(wait.Wait(ReceiveSpec){ .spec = .{ .channel = self } });
        }
        pub fn close(self: *Self) void {
            var batch: wait.Batch = .{};
            self.mutex.lock();
            self.closed = true;
            while (self.sending.pop()) |node| batch.add(node, .closed);
            while (self.receiving.pop()) |node| batch.add(node, .closed);
            self.mutex.unlock();
            batch.run();
        }

        const Entry = struct {
            value: T = undefined,
        };
        // A waiter points to its own entry through a derived operation field.
        // Keep an adapter in the node so opposite waiters can reach it.
        fn entryFor(node: *wait.Node) *Entry {
            return @ptrCast(@alignCast(node.data.?));
        }
        fn push(self: *Self, value: T) void {
            const end = (self.head + self.count) % self.slots.len;
            self.slots[end] = value;
            self.count += 1;
        }
        fn pop(self: *Self) T {
            const value = self.slots[self.head];
            self.head = (self.head + 1) % self.slots.len;
            self.count -= 1;
            return value;
        }

        const SendSpec = struct {
            channel: *Self,
            entry: Entry,
            pub const Values = ex.Values(.{});
            pub fn mutex(self: @This()) *wait.Mutex {
                return &self.channel.mutex;
            }
            pub fn attach(self: *@This(), node: *wait.Node) void {
                node.data = &self.entry;
            }
            pub fn admit(self: *@This(), node: *wait.Node, batch: *wait.Batch) void {
                const ch = self.channel;
                if (ch.closed) return batch.add(node, .closed);
                if (ch.receiving.pop()) |receiver| {
                    entryFor(receiver).value = self.entry.value;
                    batch.add(receiver, .success);
                } else if (ch.count < ch.slots.len) {
                    ch.push(self.entry.value);
                } else return ch.sending.append(node);
                batch.add(node, .success);
            }
            pub fn result(_: @This(), outcome: wait.Outcome) !Values {
                if (outcome == .closed) return error.ChannelClosed;
                return .{};
            }
        };

        const ReceiveSpec = struct {
            channel: *Self,
            entry: Entry = .{},
            pub const Values = ex.Values(.{?T});
            pub fn mutex(self: @This()) *wait.Mutex {
                return &self.channel.mutex;
            }
            pub fn attach(self: *@This(), node: *wait.Node) void {
                node.data = &self.entry;
            }
            pub fn admit(self: *@This(), node: *wait.Node, batch: *wait.Batch) void {
                const ch = self.channel;
                if (ch.count != 0) {
                    self.entry.value = ch.pop();
                    if (ch.sending.pop()) |sender| {
                        ch.push(entryFor(sender).value);
                        batch.add(sender, .success);
                    }
                    return batch.add(node, .success);
                }
                if (ch.closed) return batch.add(node, .closed);
                ch.receiving.append(node);
            }
            pub fn result(self: *@This(), outcome: wait.Outcome) !Values {
                return .{if (outcome == .closed) null else self.entry.value};
            }
        };
    };
}
