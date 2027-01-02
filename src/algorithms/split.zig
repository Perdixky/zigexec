const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const completions = @import("../protocol/completion.zig");
const traits = @import("../protocol/ownership.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const connections = @import("../execution/connect.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const fluent = @import("../execution/sender.zig");
const StartScheduler = @import("../schedulers/start_scheduler.zig");

/// Explicitly owned shared computation. Use clone() for an additional owner,
/// deinit() exactly once per owner, and sender() for a borrowed sender view.
/// Any subscriber's stop request requests stop of the shared upstream operation.
pub fn Shared(comptime S: type) type {
    return SharedWithScheduler(S, StartScheduler);
}

pub fn SharedWithScheduler(comptime S: type, comptime Scheduler: type) type {
    return struct {
        state: *State,
        const Self = @This();
        pub const Values = S.Values;
        const Result = completions.Completion(Values);

        // The heterogeneous subscription queue erases only queue notification,
        // not the receiver stored in each concrete subscription operation.
        const Waiter = struct {
            link: std.SinglyLinkedList.Node = .{},
            notify: *const fn (*Waiter) void,
        };
        const State = struct {
            pub const defers_cleanup = true;
            allocator: std.mem.Allocator,
            start_scheduler: ?Scheduler,
            references: std.atomic.Value(usize) = .init(1),
            mutex: blocking.Mutex = .{},
            operation: connections.Connection(S, *State) = undefined,
            stop: tokens.StopSource = .{},
            started: bool = false,
            result: Result = undefined,
            ready: bool = false,
            waiters: std.SinglyLinkedList = .{},
            retirement: lifetime.Cleanup(Upstream, State, retired) = .{},
            const Upstream = connections.Connection(S, *State);

            fn retain(self: *State) void {
                _ = self.references.fetchAdd(1, .monotonic);
            }
            fn release(self: *State) void {
                if (self.references.fetchSub(1, .acq_rel) != 1) return;
                if (self.started) return self.finishDestroy();
                self.retirement.start(&self.operation, self);
            }
            fn finishDestroy(self: *State) void {
                self.stop.deinit();
                self.allocator.destroy(self);
            }
            pub fn getEnv(self: *State) environment.Environment(tokens.StopToken, Scheduler) {
                return .{
                    .allocator = self.allocator,
                    .stop_token = self.stop.token(),
                    .start_scheduler = self.start_scheduler,
                };
            }
            fn complete(self: *State, result: Result) void {
                self.result = result;
                self.retirement.start(&self.operation, self);
            }
            fn retired(self: *State) void {
                if (!self.started) return self.finishDestroy();
                self.mutex.lock();
                std.safety.assert(!self.ready);
                self.ready = true;
                var waiters = self.waiters;
                self.waiters = .{};
                self.mutex.unlock();
                // Hold the upstream reference until every waiter has copied the cache.
                defer self.release();
                while (waiters.popFirst()) |link| {
                    link.* = .{};
                    const waiter: *Waiter = @fieldParentPtr("link", link);
                    waiter.notify(waiter);
                }
            }
            pub fn setValue(self: *State, result: anyerror!Values) void {
                const values = result catch |err| return self.complete(.{ .err = err });
                self.complete(.{ .value = values });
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
                    receiver: receivers.Receiver(S.Values, R),
                    waiter: Waiter = .{ .notify = notify },
                    stop_callback: receivers.StopCallbackFor(R) = .{},
                    const Op = @This();
                    pub fn start(self: *Op) void {
                        const state = self.state;
                        state.retain();
                        self.stop_callback.init(self.receiver.getEnv().stop_token, self, cancel);
                        state.mutex.lock();
                        if (state.ready) {
                            state.mutex.unlock();
                            self.finish();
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
                    fn notify(waiter: *Waiter) void {
                        const self: *Op = @fieldParentPtr("waiter", waiter);
                        self.finish();
                    }
                    fn finish(self: *Op) void {
                        const receiver = self.receiver;
                        const state = self.state;
                        self.stop_callback.deinit();
                        defer state.release();
                        receiver.complete(state.result);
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
    return create(StartScheduler, allocator, sender, null);
}

/// Supply the shared upstream's start scheduler at connect time. Keep the
/// scheduler and its backing resources alive through final upstream cleanup,
/// which precedes publication of the cached result.
pub fn splitWithScheduler(allocator: std.mem.Allocator, sender: anytype, scheduler: anytype) !SharedWithScheduler(@TypeOf(sender), @TypeOf(scheduler)) {
    return create(@TypeOf(scheduler), allocator, sender, scheduler);
}

fn create(comptime Scheduler: type, allocator: std.mem.Allocator, sender: anytype, scheduler: ?Scheduler) !SharedWithScheduler(@TypeOf(sender), Scheduler) {
    if (comptime traits.containsOwned(@TypeOf(sender).Values))
        @compileError("zigexec.split: cannot share a unique owned result; consume it before split");
    const T = SharedWithScheduler(@TypeOf(sender), Scheduler);
    const state = try allocator.create(T.State);
    state.* = .{ .allocator = allocator, .start_scheduler = scheduler };
    var pending = sender;
    connections.connectInto(&state.operation, &pending, state);
    return .{ .state = state };
}
