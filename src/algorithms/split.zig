const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const blocking = @import("../detail/blocking.zig");
const c = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const StartScheduler = @import("../schedulers/start_scheduler.zig");

/// Explicitly owned shared computation. Use clone() for an additional owner,
/// deinit() exactly once per owner, and sender() for a borrowed sender view.
/// Any subscriber's stop request requests stop of the shared upstream operation.
pub fn Shared(comptime S: type) type {
    const retains_result = @import("../execution/borrowed_result.zig").contains(S.Values);
    return struct {
        state: *State,
        const Self = @This();
        pub const Values = S.Values;
        const Result = c.Completion(Values);

        // The heterogeneous subscription queue erases only queue notification,
        // not the receiver stored in each concrete subscription operation.
        const Waiter = struct {
            link: std.SinglyLinkedList.Node = .{},
            notify: *const fn (*Waiter, *const Result) void,
        };
        const State = struct {
            pub const defers_cleanup = true;
            allocator: std.mem.Allocator,
            start_scheduler: ?StartScheduler,
            references: std.atomic.Value(usize) = .init(1),
            mutex: blocking.Mutex = .{},
            operation: @import("../execution/connect.zig").Connection(S, *State) = undefined,
            stop: c.StopSource = .{},
            started: bool = false,
            result: ?Result = null,
            waiters: std.SinglyLinkedList = .{},
            destroy_after: c.CleanupContinuation = .noop,

            fn retain(self: *State) void {
                _ = self.references.fetchAdd(1, .monotonic);
            }
            fn release(self: *State) void {
                self.releaseWith(c.CleanupContinuation.noop);
            }
            fn finishDestroy(self: *State) void {
                const after = self.destroy_after;
                self.stop.deinit();
                self.allocator.destroy(self);
                after.run();
            }
            fn releaseWith(self: *State, continuation: anytype) void {
                const cont = c.CleanupContinuation.fromValue(continuation);
                if (self.references.fetchSub(1, .acq_rel) != 1) return cont.run();
                self.destroy_after = cont;
                c.cleanupOperation(&self.operation, c.CleanupContinuation.init(self, finishDestroy));
            }
            pub fn getEnv(self: *State) c.Env {
                return .{
                    .allocator = self.allocator,
                    .stop_token = self.stop.token(),
                    .start_scheduler = self.start_scheduler,
                };
            }
            fn complete(self: *State, result: Result) void {
                self.mutex.lock();
                std.debug.assert(self.result == null);
                self.result = result;
                var waiters = self.waiters;
                self.waiters = .{};
                self.mutex.unlock();
                // Detached waiters each retain State. Release the upstream
                // reference before notification so completed subscribers can
                // deterministically retire the shared operation.
                self.release();
                while (waiters.popFirst()) |link| {
                    link.* = .{};
                    const waiter: *Waiter = @fieldParentPtr("link", link);
                    waiter.notify(waiter, &result);
                }
            }
            pub fn setValue(self: *State, result: anyerror!*const Values) void {
                const values = result catch |err| return self.complete(.{ .err = err });
                self.complete(.{ .value = values.* });
            }
            pub fn setStopped(self: *State) void {
                self.complete(.stopped);
            }
        };

        pub const View = struct {
            state: *State,
            pub const Values = S.Values;
            pub fn Operation(comptime R: type) type {
                return struct {
                    state: *State,
                    receiver: c.TypedReceiver(S.Values, R),
                    waiter: Waiter = .{ .notify = notify },
                    result: Result = undefined,
                    retains_state: if (retains_result) bool else void = if (retains_result) false else {},
                    stop_callback: c.StopCallbackFor(R) = .{},
                    started: StartGuard = .{},
                    const Op = @This();
                    pub fn start(self: *Op) void {
                        self.started.begin();
                        const state = self.state;
                        // A borrowed cached result pins State until final cleanup.
                        // Repeated observations share that single reference.
                        if (!retains_result or !self.retains_state) state.retain();
                        self.stop_callback.init(self.receiver.getEnv().stop_token, self, cancel);
                        state.mutex.lock();
                        if (state.result) |*result| {
                            state.mutex.unlock();
                            self.finish(result);
                            return;
                        }
                        const first = !state.started;
                        if (first) {
                            state.started = true;
                            state.retain(); // Independent lifetime for the upstream.
                        }
                        state.waiters.prepend(&self.waiter.link);
                        state.mutex.unlock();
                        if (first) {
                            state.operation.start();
                        }
                    }
                    fn cancel(ctx: *anyopaque) void {
                        const self: *Op = @ptrCast(@alignCast(ctx));
                        const state = self.state;
                        state.retain();
                        _ = state.stop.requestStop();
                        state.release();
                    }
                    fn notify(waiter: *Waiter, result: *const Result) void {
                        const self: *Op = @fieldParentPtr("waiter", waiter);
                        self.finish(result);
                    }
                    fn finish(self: *Op, result: *const Result) void {
                        const receiver = self.receiver;
                        const state = self.state;
                        self.result = result.*;
                        self.stop_callback.deinit();
                        if (retains_result and self.result == .value) {
                            // Downstream may forward the ticket asynchronously.
                            self.retains_state = true;
                            return receiver.complete(&self.result);
                        }
                        defer state.release();
                        receiver.complete(&self.result);
                    }
                    pub const needs_cleanup = retains_result;
                    pub fn deinitAsync(self: *Op, continuation: anytype) void {
                        if (retains_result and self.retains_state) {
                            self.retains_state = false;
                            return self.state.releaseWith(continuation);
                        }
                        continuation.run();
                    }
                };
            }
            pub fn connectInto(self: View, out: anytype, receiver: anytype) void {
                out.* = .{ .state = self.state, .receiver = .init(receiver) };
            }
        };

        pub fn clone(self: Self) Self {
            self.state.retain();
            return self;
        }
        pub fn deinit(self: *Self) void {
            const state = self.state;
            self.* = undefined;
            state.release();
        }
        /// Keep an owner alive until this view's operation is started. Started
        /// subscriptions and upstream work retain their own references.
        pub const Sender = fluent.Sender(View);
        pub fn sender(self: Self) Sender {
            return fluent.asSender(View{ .state = self.state });
        }
        pub fn requestStop(self: Self) bool {
            const state = self.state;
            state.retain();
            defer state.release();
            return state.stop.requestStop();
        }
    };
}

pub fn split(allocator: std.mem.Allocator, sender: anytype) !Shared(@TypeOf(sender)) {
    return create(allocator, sender, null);
}

/// Supply the shared upstream's start scheduler at connect time. Keep the
/// scheduler and its backing resources alive through final upstream cleanup,
/// which starts when the final owner and interested subscriptions release it.
pub fn splitWithScheduler(allocator: std.mem.Allocator, sender: anytype, scheduler: StartScheduler) !Shared(@TypeOf(sender)) {
    return create(allocator, sender, scheduler);
}

fn create(allocator: std.mem.Allocator, sender: anytype, scheduler: ?StartScheduler) !Shared(@TypeOf(sender)) {
    if (comptime @import("../execution/value_traits.zig").containsOwned(@TypeOf(sender).Values))
        @compileError("zigexec.split: cannot share a unique owned result; consume it before split or share a one-shot ticket");
    const T = Shared(@TypeOf(sender));
    const state = try allocator.create(T.State);
    state.* = .{ .allocator = allocator, .start_scheduler = scheduler };
    var pending = sender;
    c.connectInto(&state.operation, &pending, state);
    return .{ .state = state };
}
