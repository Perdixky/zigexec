//! Intrusive FIFO semaphore and bounded channels.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const fluent = @import("../execution/sender.zig");
const wait = @import("wait_queue.zig");

pub const Semaphore = struct {
    mutex: blocking.Mutex = .{},
    waiting: wait.Queue = .{},
    available: usize,
    maximum: usize,

    pub fn init(available: usize, maximum: usize) !Semaphore {
        if (maximum == 0 or available > maximum) return error.InvalidPermitCount;
        return .{ .available = available, .maximum = maximum };
    }
    pub const Acquire = fluent.Sender(wait.Wait(AcquireSpec));
    pub fn acquire(self: *Semaphore) Acquire {
        return fluent.asSender(wait.Wait(AcquireSpec){ .spec = .{ .semaphore = self } });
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
        pub const Values = @Tuple(&.{});
        pub const can_error = false;
        pub fn mutex(self: @This()) *blocking.Mutex {
            return &self.semaphore.mutex;
        }
        pub fn waitQueue(self: @This()) *wait.Queue {
            return &self.semaphore.waiting;
        }
        pub fn tryAdmit(self: @This(), node: *wait.Node, batch: *wait.Batch) bool {
            if (self.semaphore.available == 0) return false;
            self.semaphore.available -= 1;
            batch.add(node, .success);
            return true;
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
        mutex: blocking.Mutex = .{},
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
            std.debug.assert(self.sending.isEmpty() and self.receiving.isEmpty() and self.count == 0);
            self.allocator.free(self.slots);
        }
        pub const Send = fluent.Sender(wait.Wait(SendSpec));
        pub fn send(self: *Self, value: T) Send {
            return fluent.asSender(wait.Wait(SendSpec){ .spec = .{ .channel = self, .entry = .{ .value = value } } });
        }
        pub const Receive = fluent.Sender(wait.Wait(ReceiveSpec));
        pub fn receive(self: *Self) Receive {
            return fluent.asSender(wait.Wait(ReceiveSpec){ .spec = .{ .channel = self } });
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
            pub const Values = @Tuple(&.{});
            pub fn mutex(self: @This()) *blocking.Mutex {
                return &self.channel.mutex;
            }
            pub fn waitQueue(self: @This()) *wait.Queue {
                return &self.channel.sending;
            }
            pub fn attach(self: *@This(), node: *wait.Node) void {
                node.data = &self.entry;
            }
            pub fn tryAdmit(self: *@This(), node: *wait.Node, batch: *wait.Batch) bool {
                const ch = self.channel;
                if (ch.closed) {
                    batch.add(node, .closed);
                    return true;
                }
                if (ch.receiving.pop()) |receiver| {
                    entryFor(receiver).value = self.entry.value;
                    batch.add(receiver, .success);
                } else if (ch.count < ch.slots.len) {
                    ch.push(self.entry.value);
                } else return false;
                batch.add(node, .success);
                return true;
            }
            pub fn result(_: @This(), outcome: wait.Outcome) !Values {
                if (outcome == .closed) return error.ChannelClosed;
                return .{};
            }
        };

        const ReceiveSpec = struct {
            channel: *Self,
            entry: Entry = .{},
            pub const Values = @Tuple(&.{?T});
            pub const can_error = false;
            pub fn mutex(self: @This()) *blocking.Mutex {
                return &self.channel.mutex;
            }
            pub fn waitQueue(self: @This()) *wait.Queue {
                return &self.channel.receiving;
            }
            pub fn attach(self: *@This(), node: *wait.Node) void {
                node.data = &self.entry;
            }
            pub fn tryAdmit(self: *@This(), node: *wait.Node, batch: *wait.Batch) bool {
                const ch = self.channel;
                if (ch.count != 0) {
                    self.entry.value = ch.pop();
                    if (ch.sending.pop()) |sender| {
                        ch.push(entryFor(sender).value);
                        batch.add(sender, .success);
                    }
                    batch.add(node, .success);
                    return true;
                }
                if (ch.closed) {
                    batch.add(node, .closed);
                    return true;
                }
                return false;
            }
            pub fn result(self: *@This(), outcome: wait.Outcome) !Values {
                return .{if (outcome == .closed) null else self.entry.value};
            }
        };
    };
}
