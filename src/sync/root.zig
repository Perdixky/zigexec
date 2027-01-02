//! Intrusive FIFO semaphore and bounded channels.
const std = @import("std");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const receivers = @import("../execution/receiver.zig");
const blocking = @import("../detail/blocking.zig");
const fluent = @import("../execution/sender.zig");
const wait = @import("wait_queue.zig");
const scoped = @import("scoped_channel.zig");

pub const Channel = @import("channel.zig").Channel;
pub const ChannelOptions = scoped.ChannelOptions;

pub fn OpenChannel(comptime T: type) type {
    return fluent.Sender(scoped.Open(Channel(T)));
}

/// The receiver owns the channel. Call deinit() after all waiters retire.
/// Uses `options.allocator` or falls back to the receiver environment allocator.
pub fn channel(comptime T: type, options: ChannelOptions) OpenChannel(T) {
    return .{ .inner = .{ .options = options } };
}

pub const Semaphore = struct {
    mutex: blocking.Mutex = .{},
    waiting: wait.Queue = .{},
    available: usize,
    maximum: usize,

    /// Owned semaphore permit. Call
    /// `hold()` to tie its lifetime to a sender operation's cleanup, or
    /// `release()` manually (for example in `errdefer`).
    pub const Permit = struct {
        semaphore: ?*Semaphore = null,
        guard: @import("../detail/move_guard.zig").MoveGuard = .init(.live),

        pub const Hold = fluent.Sender(HoldImpl);
        pub const deinit = @This().release;

        pub fn move(self: *Permit) Permit {
            self.guard.assertEql(.live);
            const result: Permit = .{ .semaphore = self.semaphore };
            self.guard.transition(.moved);
            self.semaphore = null;
            return result;
        }

        /// Release this permit back to its semaphore (idempotent).
        pub fn release(self: *Permit) void {
            if (self.semaphore) |sem| {
                self.semaphore = null;
                self.guard.transition(.released);
                sem.release() catch unreachable;
            }
        }

        /// Resource-owning sender that holds this permit until operation cleanup,
        /// releasing it automatically on value, error, or stopped completion.
        pub fn hold(self: Permit) Hold {
            self.guard.assertEql(.live);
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
                return struct {
                    permit: Permit,
                    receiver: receivers.Receiver(Values, R),
                    const Op = @This();

                    pub fn start(self: *Op) void {
                        if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                        self.receiver.setValue(.{});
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

    pub fn init(available: usize, maximum: usize) !Semaphore {
        if (maximum == 0 or available > maximum) return error.InvalidPermitCount;
        return .{ .available = available, .maximum = maximum };
    }
    pub const Acquire = fluent.Sender(wait.Wait(AcquireSpec));
    pub const AcquirePermit = fluent.Sender(AcquirePermitImpl);
    pub const AcquireOwnedPermit = AcquirePermit;
    pub fn acquire(self: *Semaphore) Acquire {
        return fluent.asSender(wait.Wait(AcquireSpec){ .spec = .{ .semaphore = self } });
    }
    /// The permit belongs to the receiver until released or transferred.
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

    const AcquirePermitImpl = struct {
        semaphore: *Semaphore,
        pub const Values = @Tuple(&.{Permit});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                semaphore: *Semaphore,
                receiver: receivers.Receiver(Values, R),
                child: operation_contract.ChildOf(Acquire, *Op) = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    receivers.connectChild(&self.child, self.semaphore.acquire(), self);
                    self.child.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    _ = result catch |err| return self.receiver.setValue(err);
                    if (self.getEnv().stop_token.stopRequested()) {
                        self.semaphore.release() catch unreachable;
                        return self.receiver.setStopped();
                    }
                    self.receiver.setValue(Values{.{ .semaphore = self.semaphore }});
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
        pub fn result(_: @This(), _: wait.Outcome) error{}!Values {
            return .{};
        }
    };
};
