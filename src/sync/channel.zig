//! One bounded FIFO for inline sender operations and the P0260-style API.
//! The ring is allocated once. Waiters live in their operation states.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const traits = @import("../protocol/ownership.zig");
const ownership = @import("../execution/ownership.zig");
const fluent = @import("../execution/sender.zig");
const wait = @import("wait_queue.zig");

pub fn Channel(comptime T: type) type {
    const owned = traits.isChannelOwned(T);
    return struct {
        allocator: std.mem.Allocator,
        slots: []T,
        pinned: @import("../detail/move_guard.zig").SharedPin = .unbound,
        guard: @import("../detail/move_guard.zig").MoveGuard = .init(.live),
        mutex: blocking.Mutex = .{},
        sending: wait.Queue = .{},
        receiving: wait.Queue = .{},
        closed: bool = false,
        head: usize = 0,
        count: usize = 0,
        /// Set before starting operations to record peak occupancy across queues.
        peak_occupancy: ?*std.atomic.Value(usize) = null,
        const Self = @This();
        pub const Value = T;
        pub const PushInput = if (owned) *T else T;
        pub const TryPushError = error{ ChannelBusy, ChannelBusyAsync, ChannelClosed, ChannelFull };
        pub const TryPopError = error{ ChannelBusy, ChannelBusyAsync, ChannelClosed, ChannelEmpty };

        // Both endpoints borrow this channel. Keep the backing pointer opaque
        // so a callback cannot reach the opposite operations through a field.
        const Endpoint = opaque {
            fn queue(ptr: *@This()) *Self {
                return @ptrCast(@alignCast(ptr));
            }
        };
        pub const Producer = struct {
            ptr: *Endpoint,
            pub const AsyncPush = Self.AsyncPush;
            pub const Send = Self.Send;
            pub const SendOwned = Self.SendOwned;

            pub fn tryPush(self: Producer, item: PushInput) TryPushError!void {
                return self.ptr.queue().tryPush(item);
            }
            pub fn asyncPush(self: Producer, item: PushInput) Self.AsyncPush {
                return self.ptr.queue().asyncPush(item);
            }
            pub fn send(self: Producer, value: T) Self.Send {
                return self.ptr.queue().send(value);
            }
            pub fn sendOwned(self: Producer, item: *T) Self.SendOwned {
                return self.ptr.queue().sendOwned(item);
            }
            pub fn close(self: Producer) void {
                self.ptr.queue().close();
            }
            pub fn isClosed(self: Producer) bool {
                return self.ptr.queue().isClosed();
            }
            pub fn capacity(self: Producer) usize {
                return self.ptr.queue().capacity();
            }
        };
        pub const Consumer = struct {
            ptr: *Endpoint,
            pub const AsyncPop = Self.AsyncPop;
            pub const Receive = Self.Receive;

            pub fn tryPop(self: Consumer) TryPopError!T {
                return self.ptr.queue().tryPop();
            }
            pub fn asyncPop(self: Consumer) Self.AsyncPop {
                return self.ptr.queue().asyncPop();
            }
            pub fn receive(self: Consumer) Self.Receive {
                return self.ptr.queue().receive();
            }
            pub fn close(self: Consumer) void {
                self.ptr.queue().close();
            }
            pub fn isClosed(self: Consumer) bool {
                return self.ptr.queue().isClosed();
            }
            pub fn capacity(self: Consumer) usize {
                return self.ptr.queue().capacity();
            }
        };
        /// Move only before publishing endpoints or starting any operation.
        pub fn move(self: *Self) Self {
            std.safety.assert(self.sending.isEmpty() and self.receiving.isEmpty());
            self.guard.assertEql(.live);
            const moved = self.*;
            // Relocation is allowed until the first stable view is published.
            moved.pinned.assertUnchangedOrUnbound();
            self.* = .{ .allocator = moved.allocator, .slots = &.{}, .closed = true, .guard = .init(.moved) };
            return moved;
        }
        fn publish(self: *Self) void {
            self.guard.assertEql(.live);
            self.pinned.bindOrAssertUnchanged();
        }
        pub fn producer(self: *Self) Producer {
            self.publish();
            return .{ .ptr = @ptrCast(self) };
        }
        pub fn consumer(self: *Self) Consumer {
            self.publish();
            return .{ .ptr = @ptrCast(self) };
        }

        pub fn init(allocator: std.mem.Allocator, limit: usize) !Self {
            if (limit == 0) return error.InvalidChannelCapacity;
            return .{ .allocator = allocator, .slots = try allocator.alloc(T, limit) };
        }

        /// Requires exclusive access. Any unclaimed owned values are released.
        pub fn deinit(self: *Self) void {
            if (self.slots.len == 0) return;
            self.pinned.assertUnchangedOrUnbound();
            std.safety.assert(self.sending.isEmpty() and self.receiving.isEmpty());
            if (owned) {
                while (self.count != 0) {
                    var item = self.pop();
                    item.deinit();
                }
            }
            self.allocator.free(self.slots);
            self.slots = &.{};
            self.guard.transition(.released);
        }
        pub fn capacity(self: *const Self) usize {
            return self.slots.len;
        }
        pub fn getAllocator(self: *const Self) std.mem.Allocator {
            return self.allocator;
        }
        /// Snapshot only. Check the operation's own result for admission.
        pub fn isClosed(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.closed;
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
        /// Close and discard buffered values. Destructors execute outside the lock.
        pub fn drain(self: *Self) void {
            self.close();
            if (!owned) {
                self.mutex.lock();
                self.head = 0;
                self.count = 0;
                self.mutex.unlock();
                return;
            }
            while (true) {
                self.mutex.lock();
                if (self.count == 0) {
                    self.mutex.unlock();
                    return;
                }
                var item = self.pop();
                self.mutex.unlock();
                item.deinit();
            }
        }

        // P0260R23 §8.3.3.2. Even dispatching a detached waiter may block or
        // call user code. Leave the queue untouched for an async retry instead.
        pub fn tryPush(self: *Self, item: PushInput) TryPushError!void {
            comptime requireTransferable();
            if (!self.mutex.tryLock()) return error.ChannelBusy;
            defer self.mutex.unlock();
            if (self.closed) return error.ChannelClosed;
            if (self.count == self.slots.len) return error.ChannelFull;
            if (!self.receiving.isEmpty()) return error.ChannelBusyAsync;
            self.push(take(item));
        }
        pub fn tryPop(self: *Self) TryPopError!T {
            if (!self.mutex.tryLock()) return error.ChannelBusy;
            defer self.mutex.unlock();
            if (self.count == 0) return if (self.closed) error.ChannelClosed else error.ChannelEmpty;
            if (!self.sending.isEmpty()) return error.ChannelBusyAsync;
            return self.pop();
        }

        // P0260R23 §8.3.3.3. Only the return hop is unstoppable: a late
        // cancellation cannot undo a transfer after the lock was released.
        pub const AsyncPush = Send.Affine;
        pub const AsyncPop = Pop.Affine;
        pub fn asyncPush(self: *Self, item: PushInput) AsyncPush {
            return self.submission(item).affine();
        }
        pub fn asyncPop(self: *Self) AsyncPop {
            self.publish();
            const source: Pop = .{ .inner = .{ .spec = .{ .channel = self } } };
            return source.affine();
        }

        // Existing inline API. Successful receive of null denotes end of input.
        pub const Send = fluent.Sender(wait.Wait(SendSpec));
        pub const SendOwned = Send;
        pub const Receive = fluent.Sender(wait.Wait(ReceiveSpec(false)));
        const Pop = fluent.Sender(wait.Wait(ReceiveSpec(true)));
        pub fn send(self: *Self, value: T) Send {
            if (comptime owned)
                @compileError("zigexec.sync.Channel.send: use sendOwned(&item) for channel_owned types");
            return self.submission(value);
        }
        pub fn sendOwned(self: *Self, item: *T) SendOwned {
            if (comptime !owned)
                @compileError("zigexec.sync.Channel.sendOwned: requires a channel_owned type; use send(value) for value types");
            return self.submission(item);
        }
        pub fn receive(self: *Self) Receive {
            self.publish();
            return .{ .inner = .{ .spec = .{ .channel = self } } };
        }
        fn submission(self: *Self, item: PushInput) Send {
            self.publish();
            comptime requireTransferable();
            return .{ .inner = .{ .spec = .{ .channel = self, .item = item } } };
        }
        fn requireTransferable() void {
            if (!owned and traits.containsOwned(T))
                @compileError("zigexec.sync.Channel.send: wrap nested unique handles in a channel_owned type and use sendOwned");
        }
        fn take(item: PushInput) T {
            if (comptime !owned) return item;
            return ownership.moveValue(item);
        }
        fn push(self: *Self, value: T) void {
            const tail = self.slots.len - self.head;
            const end = if (self.count < tail) self.head + self.count else self.count - tail;
            self.slots[end] = value;
            self.count += 1;
            if (self.peak_occupancy) |peak| _ = peak.fetchMax(self.count, .monotonic);
        }
        fn pop(self: *Self) T {
            const value = ownership.moveValue(&self.slots[self.head]);
            self.head += 1;
            if (self.head == self.slots.len) self.head = 0;
            self.count -= 1;
            return value;
        }

        const SendSpec = struct {
            channel: *Self,
            item: PushInput,
            consumed: if (owned) bool else void = if (owned) false else {},
            // Only an admitted transfer consumes the source. Abandoning an
            // unconnected submission leaves the caller's item untouched.
            pub const discard = if (owned) disarm else null;
            fn disarm(self: *@This()) void {
                self.consumed = true;
            }
            pub const Values = @Tuple(&.{});
            pub fn mutex(self: *const @This()) *blocking.Mutex {
                return &self.channel.mutex;
            }
            pub fn waitQueue(self: *const @This()) *wait.Queue {
                return &self.channel.sending;
            }
            pub fn attach(self: *@This(), node: *wait.Node) void {
                node.slot = @ptrCast(&self.item);
            }
            pub fn tryAdmit(self: *@This(), node: *wait.Node, batch: *wait.Batch) bool {
                if (owned and self.consumed) {
                    batch.add(node, .stopped);
                    return true;
                }
                const ch = self.channel;
                if (ch.closed) {
                    batch.add(node, .closed);
                    return true;
                }
                if (ch.receiving.pop()) |receiver| {
                    if (receiver.slot_is_optional) {
                        const dest: *?T = @ptrCast(@alignCast(receiver.slot));
                        dest.* = take(self.item);
                    } else {
                        const dest: *T = @ptrCast(@alignCast(receiver.slot));
                        dest.* = take(self.item);
                    }
                    batch.add(receiver, .success);
                } else if (ch.count < ch.slots.len) {
                    ch.push(take(self.item));
                } else return false;
                batch.add(node, .success);
                return true;
            }
            pub fn result(self: *@This(), outcome: wait.Outcome) !Values {
                if (outcome == .closed) return error.ChannelClosed;
                if (owned) self.consumed = true;
                return .{};
            }
        };

        fn ReceiveSpec(comptime strict: bool) type {
            return struct {
                channel: *Self,
                output: Values = undefined,
                pub const Values = @Tuple(&.{if (strict) T else ?T});
                pub fn mutex(self: *const @This()) *blocking.Mutex {
                    return &self.channel.mutex;
                }
                pub fn waitQueue(self: *const @This()) *wait.Queue {
                    return &self.channel.receiving;
                }
                pub fn attach(self: *@This(), node: *wait.Node) void {
                    // A handoff initializes the result directly in this slot.
                    node.slot = @ptrCast(&self.output[0]);
                    node.slot_is_optional = !strict;
                }
                pub fn tryAdmit(self: *@This(), node: *wait.Node, batch: *wait.Batch) bool {
                    const ch = self.channel;
                    if (ch.count != 0) {
                        self.output[0] = ch.pop();
                        if (ch.sending.pop()) |sender| {
                            const item: *PushInput = @ptrCast(@alignCast(sender.slot));
                            ch.push(take(item.*));
                            batch.add(sender, .success);
                        }
                        batch.add(node, .success);
                        return true;
                    }
                    if (!ch.closed) return false;
                    batch.add(node, .closed);
                    return true;
                }
                pub fn result(self: *@This(), outcome: wait.Outcome) !Values {
                    if (outcome == .closed) {
                        if (strict) return error.ChannelClosed;
                        self.output[0] = null;
                    }
                    return self.output;
                }
            };
        }
    };
}
