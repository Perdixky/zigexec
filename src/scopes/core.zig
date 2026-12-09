//! Shared association-counting core for SimpleCountingScope and CountingScope.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const Task = @import("../detail/task.zig").Task;
const StartScheduler = @import("../schedulers/start_scheduler.zig");
const c = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const Empty = @Tuple(&.{});

const check_lifetime = std.debug.runtime_safety;

pub fn Core(comptime has_dispatch_guard: bool) type {
    return struct {
        const Self = @This();
        pub const State = enum { unused, open, closed, open_and_joining, closed_and_joining, unused_and_closed, joined };
        pub const max_associations = std.math.maxInt(usize);

        mutex: blocking.Mutex = .{},
        state: State = .unused,
        count: usize = 0,
        dispatches: if (has_dispatch_guard) usize else void = if (has_dispatch_guard) 0 else {},
        waiters: std.SinglyLinkedList = .{},

        pub fn deinit(self: *Self) void {
            if (!check_lifetime) return;
            self.mutex.lock();
            defer self.mutex.unlock();
            const no_dispatches = if (comptime has_dispatch_guard) self.dispatches == 0 else true;
            std.debug.assert(self.count == 0 and no_dispatches and self.waiters.first == null);
            std.debug.assert(self.state == .unused or self.state == .unused_and_closed or self.state == .joined);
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
            /// Transfer to a release action usable after operation storage is freed.
            pub fn takeReleaseAction(self: *@This()) c.Scope.ReleaseAction {
                const scope = self.scope orelse return .{};
                self.scope = null;
                return .{ .context = scope, .release_fn = releaseErased };
            }
            fn releaseErased(context: *anyopaque) void {
                const scope: *Self = @ptrCast(@alignCast(context));
                scope.release();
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
            std.debug.assert(self.count != 0);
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
            comptime std.debug.assert(has_dispatch_guard);
            self.mutex.lock();
            self.dispatches += 1;
            self.mutex.unlock();
        }

        pub fn endDispatch(self: *Self) void {
            comptime std.debug.assert(has_dispatch_guard);
            self.mutex.lock();
            std.debug.assert(self.dispatches != 0);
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
            pub const can_error = true;
            pub fn Operation(comptime R: type) type {
                return struct {
                    scope: *Self,
                    receiver: c.TypedReceiver(Empty, R),
                    waiter: Task = .{ .run = notifyReady },
                    transfer: c.OperationOf(StartScheduler.Schedule, c.TypedReceiver(Empty, R)) = undefined,
                    scheduler_error: ?anyerror = null,
                    started: StartGuard = .{},
                    pub fn start(self: *@This()) void {
                        self.started.begin();
                        const scope = self.scope;
                        scope.mutex.lock();
                        if (scope.isIdleLocked()) {
                            scope.state = .joined;
                            scope.mutex.unlock();
                            const receiver = self.receiver;
                            if (self.scheduler_error) |err| receiver.setError(err) else receiver.setValue(&.{});
                        } else {
                            scope.state = switch (scope.state) {
                                .unused, .open, .open_and_joining => .open_and_joining,
                                .unused_and_closed, .closed, .closed_and_joining => .closed_and_joining,
                                .joined => if (comptime has_dispatch_guard) .closed_and_joining else unreachable,
                            };
                            scope.waiters.prepend(&self.waiter.link);
                            scope.mutex.unlock();
                        }
                    }
                    fn notifyReady(waiter: *Task) void {
                        const self: *@This() = @fieldParentPtr("waiter", waiter);
                        if (self.scheduler_error) |err| self.receiver.setError(err) else self.transfer.start();
                    }
                };
            }
            pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                out.* = .{ .scope = self.scope, .receiver = .init(receiver) };
                if (out.receiver.getEnv().getStartScheduler()) |scheduler| {
                    scheduler.schedule().connectInto(&out.transfer, out.receiver);
                } else |err| {
                    // A runtime Env cannot reject connect at compile time. Still
                    // drain associations before reporting an invalid environment.
                    out.scheduler_error = err;
                }
            }
        };
    };
}
