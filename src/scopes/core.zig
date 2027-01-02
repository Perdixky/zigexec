//! Shared association-counting core for SimpleCountingScope and CountingScope.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const Task = @import("../detail/task.zig").Task;
const scheduled = @import("../detail/scheduled.zig");
const environment = @import("../protocol/environment.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const receivers = @import("../execution/receiver.zig");
const fluent = @import("../execution/sender.zig");
const Empty = @Tuple(&.{});

pub fn Core(comptime has_dispatch_guard: bool) type {
    return struct {
        const Self = @This();
        const State = enum { unused, open, closed, open_and_joining, closed_and_joining, unused_and_closed, joined };
        pub const max_associations = std.math.maxInt(usize);

        mutex: blocking.Mutex = .{},
        state: State = .unused,
        count: usize = 0,
        dispatches: if (has_dispatch_guard) usize else void = if (has_dispatch_guard) 0 else {},
        waiters: std.SinglyLinkedList = .{},

        pub fn deinit(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const no_dispatches = if (comptime has_dispatch_guard) self.dispatches == 0 else true;
            const destructible = self.count == 0 and no_dispatches and self.waiters.first == null and
                (self.state == .unused or self.state == .unused_and_closed or self.state == .joined);
            if (!destructible) @panic("zigexec: counting scope destroyed while still active or unjoined");
        }

        pub const Association = struct {
            scope: ?*Self = null,
            pub fn isEngaged(self: @This()) bool {
                return self.scope != null;
            }
            /// Explicit ownership transfer: ordinary assignment is NOT a clone.
            pub fn take(self: *@This()) @This() {
                const result = self.*;
                self.* = .{};
                return result;
            }
            pub fn tryAssociate(self: @This()) @This() {
                return if (self.scope) |scope| scope.tryAssociate() else .{};
            }
            pub fn deinit(self: *@This()) void {
                const scope = self.scope orelse return;
                self.scope = null;
                scope.release();
            }
        };

        pub fn tryAssociate(self: *Self) Association {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.count == max_associations) return .{};
            switch (self.state) {
                .unused => self.state = .open,
                .open, .open_and_joining => {},
                else => return .{},
            }
            self.count += 1;
            return .{ .scope = self };
        }

        pub fn close(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.state = switch (self.state) {
                .unused => .unused_and_closed,
                .open => .closed,
                .open_and_joining => .closed_and_joining,
                else => self.state,
            };
        }

        fn release(self: *Self) void {
            self.mutex.lock();
            std.safety.assert(self.count != 0);
            self.count -= 1;
            const waiters = self.detachReadyLocked();
            self.mutex.unlock();
            notify(waiters); // May destroy self. No further scope access.
        }

        fn isIdleLocked(self: *const Self) bool {
            return self.count == 0 and (if (comptime has_dispatch_guard) self.dispatches == 0 else true);
        }

        fn detachReadyLocked(self: *Self) std.SinglyLinkedList {
            if (!self.isIdleLocked()) return .{};
            if (self.state != .open_and_joining and self.state != .closed_and_joining) return .{};
            self.state = .joined;
            const waiters = self.waiters;
            self.waiters = .{};
            return waiters;
        }

        fn notify(waiters: std.SinglyLinkedList) void {
            var list = waiters;
            while (list.popFirst()) |link| {
                link.* = .{};
                const waiter: *Task = @fieldParentPtr("link", link);
                waiter.run(waiter);
            }
        }

        pub fn beginDispatch(self: *Self) void {
            comptime std.safety.assert(has_dispatch_guard);
            self.mutex.lock();
            self.dispatches += 1;
            self.mutex.unlock();
        }

        pub fn endDispatch(self: *Self) void {
            comptime std.safety.assert(has_dispatch_guard);
            self.mutex.lock();
            std.safety.assert(self.dispatches != 0);
            self.dispatches -= 1;
            const waiters = self.detachReadyLocked();
            self.mutex.unlock();
            notify(waiters);
        }

        pub const Join = fluent.Sender(JoinImpl);
        pub fn join(self: *Self) Join {
            return fluent.asSender(JoinImpl{ .scope = self });
        }

        const JoinImpl = struct {
            scope: *Self,
            pub const Values = Empty;
            // Scheduling completion may report scheduler error/stopped, never task errors.
            pub fn Operation(comptime R: type) type {
                return struct {
                    scope: *Self,
                    receiver: receivers.Receiver(Empty, R),
                    waiter: Task = .{ .run = notifyReady },
                    transfer: operation_contract.ChildOf(scheduled.Schedule(environment.StartSchedulerOf(receiver_contract.EnvOf(R))), receivers.Receiver(Empty, R)) = undefined,
                    scheduler_error: ?anyerror = null,
                    pub fn start(self: *@This()) void {
                        const scope = self.scope;
                        scope.mutex.lock();
                        if (scope.state == .joined or scope.isIdleLocked()) {
                            scope.state = .joined;
                            scope.mutex.unlock();
                            const receiver = self.receiver;
                            if (self.scheduler_error) |err| receiver.setValue(err) else receiver.setValue(.{});
                        } else {
                            scope.state = switch (scope.state) {
                                .unused, .open, .open_and_joining => .open_and_joining,
                                .unused_and_closed, .closed, .closed_and_joining => .closed_and_joining,
                                .joined => unreachable,
                            };
                            scope.waiters.prepend(&self.waiter.link);
                            scope.mutex.unlock();
                        }
                    }
                    fn notifyReady(waiter: *Task) void {
                        const self: *@This() = @fieldParentPtr("waiter", waiter);
                        if (self.scheduler_error) |err| self.receiver.setValue(err) else self.transfer.start();
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .scope = self.scope, .receiver = .init(receiver) };
                if (out.receiver.getEnv().getStartScheduler()) |scheduler| {
                    receivers.connectChild(&out.transfer, scheduled.schedule(scheduler), out.receiver);
                } else |err| {
                    // A runtime Env cannot reject connect at compile time. Still
                    // drain associations before reporting an invalid environment.
                    out.scheduler_error = err;
                }
            }
        };
    };
}
