//! P3149 + P3815 `spawn_future`: eagerly launch work into an async scope and
//! return a directly composable value-owning one-shot Sender to observe its result.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const scope_contract = @import("../protocol/scope.zig");
const completions = @import("../protocol/completion.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const connections = @import("../execution/connect.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const fluent = @import("../execution/sender.zig");
const with_stop_token = @import("../algorithms/with_stop_token.zig");
const types = @import("../types.zig");

pub fn SpawnFuture(comptime S: type, comptime Token: type) type {
    comptime scope_contract.requireScopeToken(Token, "spawnFuture");
    const Wrapped = @TypeOf(@as(Token, undefined).wrap(@as(S, undefined)));
    const ResultValues = Wrapped.Values;
    const Control = struct {
        const Self = @This();
        const Phase = enum { running, consumer_waiting, ready, consumed, abandoned };

        stop_source: tokens.StopSource = .{},
        mutex: blocking.Mutex = .{},
        refs: usize = 2,
        phase: Phase = .running,
        result: completions.Completion(ResultValues) = undefined,
        cancel_pending: bool = false,
        waiter_ctx: ?*anyopaque = null,
        waiter_notify: ?*const fn (*anyopaque) void = null,
        destroy_fn: *const fn (*Self) void,

        fn retainRef(self: *Self) void {
            self.mutex.lock();
            self.refs += 1;
            self.mutex.unlock();
        }

        fn releaseRef(self: *Self) void {
            self.mutex.lock();
            const last = self.releaseRefLocked();
            self.mutex.unlock();
            if (last) self.destroy_fn(self);
        }

        fn releaseRefLocked(self: *Self) bool {
            std.safety.assert(self.refs != 0);
            self.refs -= 1;
            return self.refs == 0;
        }

        // LWG 4540. The stop request can synchronously publish a result,
        // remove the callback and destroy the observing operation. Keep a
        // separate reference and arbitrate with publication under the mutex.
        fn cancel(self: *Self) void {
            self.retainRef();
            defer self.releaseRef();
            _ = self.stop_source.requestStop();
            self.mutex.lock();
            switch (self.phase) {
                .running => self.cancel_pending = true,
                .consumer_waiting => {
                    const wake = self.waiter_notify.?;
                    const ctx = self.waiter_ctx.?;
                    self.phase = .abandoned;
                    self.mutex.unlock();
                    return wake(ctx);
                },
                else => {},
            }
            self.mutex.unlock();
        }

        fn abandon(self: *Self) void {
            self.mutex.lock();
            const pending = self.phase == .running;
            if (pending) self.phase = .abandoned;
            self.mutex.unlock();
            // The observer still owns its reference throughout dispatch.
            if (pending) _ = self.stop_source.requestStop();
            self.releaseRef();
        }
    };

    return fluent.Sender(struct {
        control: ?*Control = null,
        const Impl = @This();
        pub const Values = Wrapped.Values;
        pub const SharedControl = Control;

        /// Abandon an unconnected future: requests cancellation of the background
        /// operation and releases the future's ownership of shared state.
        pub fn deinit(self: *Impl) void {
            const ctrl = self.control orelse return;
            self.control = null;
            ctrl.abandon();
        }

        /// Set this future to empty, making `deinit()` a no-op, and return ownership.
        pub fn move(self: *Impl) Impl {
            const moved = self.*;
            self.control = null;
            return moved;
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                control: ?*Control,
                receiver: receivers.Receiver(ResultValues, R),
                stop_callback: receivers.StopCallbackFor(R) = .{},
                const Op = @This();

                pub fn start(self: *Op) void {
                    const ctrl = self.control orelse {
                        self.receiver.setStopped();
                        return;
                    };
                    self.stop_callback.init(self.receiver.getEnv().stop_token, self, onStop);
                    ctrl.mutex.lock();
                    if (ctrl.phase == .ready) {
                        ctrl.phase = .consumed;
                        ctrl.mutex.unlock();
                        self.finish(ctrl);
                        return;
                    }
                    if (ctrl.cancel_pending) {
                        ctrl.phase = .abandoned;
                        ctrl.mutex.unlock();
                        return self.finish(ctrl);
                    }
                    ctrl.phase = .consumer_waiting;
                    ctrl.waiter_ctx = self;
                    ctrl.waiter_notify = notifyReady;
                    ctrl.mutex.unlock();
                }

                fn onStop(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (self.control) |ctrl| ctrl.cancel();
                }

                fn notifyReady(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    self.finish(self.control.?);
                }

                fn finish(self: *Op, ctrl: *Control) void {
                    self.stop_callback.deinit();
                    self.control = null;
                    // Snapshot the terminal result before dropping the last reference.
                    const result: completions.Completion(ResultValues) = if (ctrl.phase == .abandoned) .stopped else ctrl.result;
                    ctrl.releaseRef();
                    self.receiver.complete(result);
                }

                pub fn deinit(self: *Op) void {
                    if (self.control) |ctrl| {
                        self.control = null;
                        ctrl.abandon();
                    }
                }
            };
        }

        pub fn connectInto(self: Impl, out: anytype, receiver: anytype) void {
            out.* = .{ .control = self.control, .receiver = .init(receiver) };
        }
    });
}

/// Eagerly start `sender` associated with `token`, returning a directly
/// composable one-shot future sender that delivers its completion result.
/// If the scope is already closed, returns a stopped future without allocating.
pub fn spawnFuture(sender: anytype, token: anytype, env: anytype) !SpawnFuture(@TypeOf(sender), @TypeOf(token)) {
    const S = @TypeOf(sender);
    const Token = @TypeOf(token);
    comptime scope_contract.requireScopeToken(Token, "spawnFuture");
    const Future = SpawnFuture(S, Token);
    const Control = Future.Implementation.SharedControl;

    var association = token.tryAssociate();
    if (!association.isEngaged()) {
        // A stopped future is a successful handoff. Errors below instead
        // leave ownership with the caller, just like a failed spawn.
        var rejected = sender;
        lifetime.discardSender(&rejected);
        return .{ .inner = .{ .control = null } };
    }
    errdefer association.deinit();

    const E = environment.Normalize(@TypeOf(env));
    const normalized = environment.normalize(env);
    const allocator = try normalized.getAllocator();

    const wrapped = token.wrap(sender);
    const Wrapped = @TypeOf(wrapped);
    const Inner = types.WithStopToken(Wrapped);
    const Association = @TypeOf(association);

    const Node = struct {
        control: Control,
        env: @TypeOf(env),
        association: Association,
        operation: connections.Connection(Inner, *@This()) = undefined,
        retirement: lifetime.Cleanup(connections.Connection(Inner, *Self), Self, cleaned) = .{},
        const Self = @This();

        pub fn getEnv(self: *Self) E {
            return environment.normalize(self.env);
        }
        pub fn setValue(self: *Self, result: anyerror!Wrapped.Values) void {
            const values = result catch |err| return self.completeBackground(.{ .err = err });
            self.completeBackground(.{ .value = values });
        }
        pub fn setStopped(self: *Self) void {
            self.completeBackground(.stopped);
        }

        fn completeBackground(self: *Self, result: completions.Completion(Wrapped.Values)) void {
            self.control.result = result;
            self.retirement.start(&self.operation, self);
        }

        fn cleaned(node: *Self) void {
            const ctrl = &node.control;
            ctrl.mutex.lock();
            var notify_ctx: ?*anyopaque = null;
            var notify_fn: ?*const fn (*anyopaque) void = null;
            if (ctrl.phase == .consumer_waiting) {
                notify_ctx = ctrl.waiter_ctx;
                notify_fn = ctrl.waiter_notify;
                ctrl.phase = .consumed;
            } else if (ctrl.phase == .running) {
                ctrl.phase = .ready;
            }
            const destroy_now = ctrl.releaseRefLocked();
            ctrl.mutex.unlock();
            if (notify_fn) |func| {
                func(notify_ctx.?);
            } else if (destroy_now) {
                destroy(ctrl);
            }
        }

        fn destroy(ctrl: *Control) void {
            const node: *Self = @fieldParentPtr("control", ctrl);
            var assoc = node.association.take();
            const alloc = node.getEnv().allocator.?;
            // The last reference implies the background completion is published.
            // A ready or abandoned result was never handed to a receiver.
            if (ctrl.phase != .consumed) ctrl.result.discardValue();
            ctrl.stop_source.deinit();
            alloc.destroy(node);
            assoc.deinit(); // Only after ALL uses of the allocator end.
        }
    };

    const node = try allocator.create(Node);
    node.* = .{
        .control = .{
            .destroy_fn = Node.destroy,
        },
        .env = env,
        .association = association.take(),
    };
    var inner = fluent.asSender(with_stop_token.withStopToken(wrapped, node.control.stop_source.token()));
    connections.connectInto(&node.operation, &inner, node);
    node.operation.start(); // May complete inline; consumer ref (refs >= 1) keeps node alive.
    return .{ .inner = .{ .control = &node.control } };
}
