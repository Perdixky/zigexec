//! Intrusive FIFO semaphore and bounded channels.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const fluent = @import("../execution/sender.zig");
const value_traits = @import("../execution/value_traits.zig");
const wait = @import("wait_queue.zig");
const scoped = @import("scoped_channel.zig");

pub const ChannelOptions = scoped.ChannelOptions;

pub fn ChannelView(comptime T: type) type {
    return scoped.View(Channel(T));
}

pub fn OpenChannel(comptime T: type) type {
    return fluent.Sender(scoped.Open(Channel(T)));
}

/// Resource-owning sender that allocates a bounded channel on start, publishes
/// a borrowed ChannelView on the value channel, and drains + frees on cleanup.
/// Uses `options.allocator` or falls back to the receiver environment allocator.
pub fn channel(comptime T: type, options: ChannelOptions) OpenChannel(T) {
    return .{ .inner = .{ .options = options } };
}

pub const Semaphore = struct {
    mutex: blocking.Mutex = .{},
    waiting: wait.Queue = .{},
    available: usize,
    maximum: usize,

    /// Owned semaphore permit transferred out of a `PermitTicket`. Call
    /// `hold()` to tie its lifetime to a sender operation's cleanup, or
    /// `release()` manually (for example in `errdefer`).
    pub const Permit = struct {
        semaphore: ?*Semaphore = null,

        pub const Hold = fluent.Sender(HoldImpl);

        /// Release this permit back to its semaphore (idempotent).
        pub fn release(self: *Permit) void {
            if (self.semaphore) |sem| {
                self.semaphore = null;
                sem.release() catch unreachable;
            }
        }

        /// Resource-owning sender that holds this permit until operation cleanup,
        /// releasing it automatically on value, error, or stopped completion.
        pub fn hold(self: Permit) Hold {
            return fluent.asSender(HoldImpl{ .permit = self });
        }

        const HoldImpl = struct {
            permit: Permit,
            pub const Values = @Tuple(&.{});
            pub const can_error = false;
            pub const one_shot = true;
            const Self = @This();

            pub fn deinit(self: *Self) void {
                self.permit.release();
            }

            pub fn Operation(comptime R: type) type {
                const Core = @import("../execution/protocol.zig");
                const StartGuard = @import("../detail/start_guard.zig").StartGuard;
                return struct {
                    permit: Permit,
                    receiver: Core.TypedReceiver(Values, R),
                    output: Values = .{},
                    started: StartGuard = .{},
                    const Op = @This();

                    pub fn start(self: *Op) void {
                        self.started.begin();
                        if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        self.receiver.setValue(&self.output);
                    }
                    pub fn cleanup(self: *Op, continuation: anytype) void {
                        self.permit.release();
                        continuation.run();
                    }
                };
            }

            pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
                out.* = .{ .permit = self.permit, .receiver = .init(receiver) };
            }
        };
    };

    /// One-shot borrowed ticket yielded by `acquirePermit()`. If never taken,
    /// the enclosing `acquirePermit()` operation automatically releases the
    /// permit on cleanup. Call `take()` in a continuation to transfer ownership
    /// to another task via `Permit.hold()`.
    pub const PermitTicket = struct {
        slot: *TicketSlot,
        pub const borrowed_result = true;

        const TicketSlot = struct {
            semaphore: std.atomic.Value(?*Semaphore) = .init(null),
        };

        pub fn take(self: PermitTicket) !Permit {
            const sem = self.slot.semaphore.swap(null, .acq_rel) orelse return error.ResourceAlreadyTaken;
            return .{ .semaphore = sem };
        }
    };

    pub fn init(available: usize, maximum: usize) !Semaphore {
        if (maximum == 0 or available > maximum) return error.InvalidPermitCount;
        return .{ .available = available, .maximum = maximum };
    }
    pub const Acquire = fluent.Sender(wait.Wait(AcquireSpec));
    pub const AcquirePermit = fluent.Sender(AcquirePermitImpl);
    pub fn acquire(self: *Semaphore) Acquire {
        return fluent.asSender(wait.Wait(AcquireSpec){ .spec = .{ .semaphore = self } });
    }
    /// Resource-owning acquire: yields a one-shot `PermitTicket` whose permit
    /// is automatically released on operation cleanup unless transferred via
    /// `ticket.take()`.
    pub fn acquirePermit(self: *Semaphore) AcquirePermit {
        return fluent.asSender(AcquirePermitImpl{ .semaphore = self });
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

    const AcquirePermitImpl = struct {
        semaphore: *Semaphore,
        pub const Values = @Tuple(&.{PermitTicket});
        pub const can_error = false;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const Core = @import("../execution/protocol.zig");
            return struct {
                semaphore: *Semaphore,
                receiver: Core.TypedReceiver(Values, R),
                slot: PermitTicket.TicketSlot = .{},
                output: Values = undefined,
                child: Core.OperationOf(Acquire, *Op) = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) Core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    Core.connectChild(&self.child, self.semaphore.acquire(), self);
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (self.slot.semaphore.swap(null, .acq_rel)) |sem| {
                        sem.release() catch unreachable;
                    }
                    continuation.run();
                }
                pub fn setValue(self: *Op, _: *const Acquire.Values) void {
                    if (self.getEnv().stop_token.stopRequested()) {
                        self.semaphore.release() catch unreachable;
                        return self.receiver.setStopped();
                    }
                    self.slot.semaphore.store(self.semaphore, .release);
                    self.output = .{.{ .slot = &self.slot }};
                    self.receiver.setValue(&self.output);
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .semaphore = self.semaphore, .receiver = .init(receiver) };
        }
    };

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
    const source = @import("../pipeline/source.zig");
    const immediate = @import("../senders/immediate.zig");
    const JustEmpty = @import("../types.zig").Just(.{});
    const owned = value_traits.isChannelOwned(T);
    const Item = if (owned) *T else T;
    return struct {
        allocator: std.mem.Allocator,
        slots: []T,
        mutex: blocking.Mutex = .{},
        sending: wait.Queue = .{},
        receiving: wait.Queue = .{},
        closed: bool = false,
        head: usize = 0,
        count: usize = 0,
        /// Set before starting operations to record peak occupancy across queues.
        peak_occupancy: ?*std.atomic.Value(usize) = null,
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
        pub const Send = fluent.Sender(wait.Wait(SendSpec(false)));
        pub const SendOwned = fluent.Sender(wait.Wait(SendSpec(true)));
        pub fn send(self: *Self, value: T) Send {
            if (comptime owned)
                @compileError("zigexec.sync.Channel.send: use sendOwned(&item) for channel_owned types");
            if (comptime value_traits.containsOwned(T))
                @compileError("zigexec.sync.Channel.send: wrap nested unique handles in a channel_owned type and use sendOwned");
            return fluent.asSender(wait.Wait(SendSpec(false)){ .spec = .{ .channel = self, .entry = .{ .value = value } } });
        }
        /// Explicitly transfer ownership of a `channel_owned` item on admission.
        /// If the send is cancelled or the channel is closed, `*item` remains owned by the caller.
        pub fn sendOwned(self: *Self, item: *T) SendOwned {
            if (comptime !owned)
                @compileError("zigexec.sync.Channel.sendOwned: requires a channel_owned type; use send(value) for value types");
            return fluent.asSender(wait.Wait(SendSpec(true)){ .spec = .{ .channel = self, .entry = .{ .transfer = item } } });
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

        /// Close and discard any remaining items. Wait for branch completion
        /// before destroying the channel.
        pub fn drain(self: *Self) void {
            self.close();
            while (true) {
                self.mutex.lock();
                if (self.count == 0) {
                    self.mutex.unlock();
                    return;
                }
                var item = self.pop();
                self.mutex.unlock();
                if (owned) item.deinit();
            }
        }

        pub const Reader = source.FromPull(ReadEndpoint);
        pub fn reader(self: *Self) Reader {
            return source.fromPull(ReadEndpoint{ .channel = self });
        }

        const ReadEndpoint = struct {
            channel: *Self,
            pending: if (owned) ?T else void = if (owned) null else {},
            const Endpoint = @This();

            const Offer = struct {
                endpoint: *Endpoint,
                pub fn call(self: @This(), item: ?T) ?*T {
                    self.endpoint.pending = item;
                    return if (self.endpoint.pending) |*value| value else null;
                }
            };
            pub fn pull(self: *Endpoint) if (owned) Receive.Then(Offer, .{}) else Receive {
                const receive_item = self.channel.receive();
                return if (owned) receive_item.then(Offer, .{self}) else receive_item;
            }
            pub fn finish(self: *Endpoint) void {
                if (owned) if (self.pending) |*item| {
                    item.deinit();
                    self.pending = null;
                };
            }
            pub fn retire(self: *Endpoint) JustEmpty {
                // This call follows downstream cleanup. The returned sender
                // has no further use of the released item.
                self.finish();
                return fluent.asSender(immediate.just(.{}));
            }
        };

        pub const Writer = WriteEndpoint(false);
        pub fn writer(self: *Self) Writer {
            return .{ .channel = self };
        }

        pub const BorrowedWriter = WriteEndpoint(true);
        /// For borrowed values whose backing storage is kept alive by the caller
        /// through the queued item's delivery and downstream cleanup.
        pub fn borrowedWriter(self: *Self) BorrowedWriter {
            return .{ .channel = self };
        }

        fn WriteEndpoint(comptime allow_borrow: bool) type {
            if (!allow_borrow and !value_traits.isTransferable(T))
                @compileError("zigexec.sync.Channel.writer: use independent or transferable items, or explicitly use borrowedWriter");

            return struct {
                channel: *Self,
                pub const Push = if (owned) SendOwned else Send;

                pub fn push(self: *const @This(), item: Item) Push {
                    if (comptime owned) return self.channel.sendOwned(item);
                    return self.channel.send(item);
                }
                pub fn finish(self: *const @This()) JustEmpty {
                    self.channel.close();
                    return fluent.asSender(immediate.just(.{}));
                }
            };
        }

        const Entry = struct {
            value: T = undefined,
            transfer: if (owned) ?*T else void = if (owned) null else {},

            fn take(self: *Entry) T {
                if (owned) if (self.transfer) |item| return item.take();
                return self.value;
            }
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
            if (self.peak_occupancy) |peak| _ = peak.fetchMax(self.count, .monotonic);
        }
        fn pop(self: *Self) T {
            const value = self.slots[self.head];
            self.head = (self.head + 1) % self.slots.len;
            self.count -= 1;
            return value;
        }

        fn SendSpec(comptime is_owned_transfer: bool) type {
            return struct {
                channel: *Self,
                entry: Entry,
                pub const Values = @Tuple(&.{});
                pub const one_shot = is_owned_transfer;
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
                        entryFor(receiver).value = self.entry.take();
                        batch.add(receiver, .success);
                    } else if (ch.count < ch.slots.len) {
                        ch.push(self.entry.take());
                    } else return false;
                    batch.add(node, .success);
                    return true;
                }
                pub fn result(_: @This(), outcome: wait.Outcome) !Values {
                    if (outcome == .closed) return error.ChannelClosed;
                    return .{};
                }
            };
        }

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
                        ch.push(entryFor(sender).take());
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
