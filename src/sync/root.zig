//! Intrusive FIFO semaphore and bounded channels.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const fluent = @import("../execution/sender.zig");
const wait = @import("wait_queue.zig");
const scoped = @import("scoped_channel.zig");

pub const Channel = @import("channel.zig").Channel;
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
        pub const owned_value = true;
        pub const deinit = @This().release;

        pub fn move(self: *Permit) Permit {
            const result: Permit = .{ .semaphore = self.semaphore };
            self.semaphore = null;
            return result;
        }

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
                    pub fn deinit(self: *Op) void {
                        self.permit.release();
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

        pub const take = move;
        pub fn move(self: PermitTicket) !Permit {
            const sem = self.slot.semaphore.swap(null, .acq_rel) orelse return error.ResourceAlreadyTaken;
            return .{ .semaphore = sem };
        }
    };

    pub fn init(available: usize, maximum: usize) !Semaphore {
        if (maximum == 0 or available > maximum) return error.InvalidPermitCount;
        return .{ .available = available, .maximum = maximum };
    }
    pub const Acquire = fluent.Sender(wait.Wait(AcquireSpec));
    pub const AcquirePermit = fluent.Sender(AcquirePermitImpl(false));
    pub const AcquireOwnedPermit = fluent.Sender(AcquirePermitImpl(true));
    pub fn acquire(self: *Semaphore) Acquire {
        return fluent.asSender(wait.Wait(AcquireSpec){ .spec = .{ .semaphore = self } });
    }
    /// Resource-owning acquire: yields a one-shot `PermitTicket` whose permit
    /// is automatically released on operation cleanup unless transferred via
    /// `ticket.move()`.
    pub fn acquirePermit(self: *Semaphore) AcquirePermit {
        return .{ .inner = .{ .semaphore = self } };
    }
    /// Transfer a permit directly. Its lifetime is independent of the operation.
    pub fn acquireOwnedPermit(self: *Semaphore) AcquireOwnedPermit {
        return .{ .inner = .{ .semaphore = self } };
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

    fn AcquirePermitImpl(comptime owned: bool) type {
        return struct {
            semaphore: *Semaphore,
            pub const Values = @Tuple(&.{if (owned) Permit else PermitTicket});
            const Self = @This();

            pub fn Operation(comptime R: type) type {
                const Core = @import("../execution/protocol.zig");
                return struct {
                    semaphore: *Semaphore,
                    receiver: Core.TypedReceiver(Values, R),
                    slot: if (owned) void else PermitTicket.TicketSlot = if (owned) {} else .{},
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
                    pub const needs_cleanup = !owned;
                    // An untaken ticket must return its permit before the next acquire.
                    pub const reset = deinit;
                    pub fn deinit(self: *Op) void {
                        if (owned) return;
                        if (self.slot.semaphore.swap(null, .acq_rel)) |sem| {
                            sem.release() catch unreachable;
                        }
                    }
                    pub fn setValue(self: *Op, result: anytype) void {
                        _ = result catch |err| return self.receiver.setValue(err);
                        if (self.getEnv().stop_token.stopRequested()) {
                            self.semaphore.release() catch unreachable;
                            return self.receiver.setStopped();
                        }
                        if (owned) {
                            self.output = .{.{ .semaphore = self.semaphore }};
                        } else {
                            self.slot.semaphore.store(self.semaphore, .release);
                            self.output = .{.{ .slot = &self.slot }};
                        }
                        self.receiver.setValue(&self.output);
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
    }

    const AcquireSpec = struct {
        semaphore: *Semaphore,
        pub const Values = @Tuple(&.{});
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
        pub fn result(_: @This(), _: wait.Outcome) error{}!*const Values {
            return &.{};
        }
    };
};
