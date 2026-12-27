//! P3149 + P3815 `spawn_future`: eagerly launch work into an async scope and
//! return a directly composable value-owning one-shot Sender to observe its result.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
const Connection = @import("../execution/connect.zig").Connection;
const fluent = @import("../execution/sender.zig");
const with_stop_token = @import("../algorithms/with_stop_token.zig");
const types = @import("../types.zig");

pub fn SpawnFuture(comptime S: type, comptime Token: type) type {
    comptime diagnostics.requireScopeToken(Token, "spawnFuture");
    const Wrapped = @TypeOf(@as(Token, undefined).wrap(@as(S, undefined)));
    if (@import("../execution/borrowed_result.zig").contains(Wrapped.Values))
        @compileError("zigexec.spawnFuture: completion values must survive spawned operation cleanup; consume borrowed views before spawnFuture");
    const ResultValues = Wrapped.Values;
    const Control = struct {
        const Self = @This();
        const Phase = enum { running, consumer_waiting, ready, consumed, abandoned };

        stop_source: c.StopSource = .{},
        mutex: blocking.Mutex = .{},
        refs: usize = 2,
        phase: Phase = .running,
        result: c.Completion(ResultValues) = undefined,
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
            std.debug.assert(self.refs != 0);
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
                receiver: c.TypedReceiver(ResultValues, R),
                result: c.Completion(ResultValues) = undefined,
                stop_callback: c.StopCallbackFor(R) = .{},
                started: StartGuard = .{},
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.started.begin();
                    const ctrl = self.control orelse {
                        self.receiver.setStopped();
                        return;
                    };
                    self.stop_callback.init(self.receiver.getEnv().stop_token, self, onStop);
                    ctrl.mutex.lock();
                    if (ctrl.phase == .ready) {
                        self.result = ctrl.result;
                        ctrl.phase = .consumed;
                        ctrl.mutex.unlock();
                        self.finish(ctrl);
                        return;
                    }
                    if (ctrl.cancel_pending) {
                        ctrl.phase = .abandoned;
                        ctrl.mutex.unlock();
                        self.result = .stopped;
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
                    const ctrl = self.control.?;
                    self.result = if (ctrl.phase == .abandoned) .stopped else ctrl.result;
                    self.finish(ctrl);
                }

                fn finish(self: *Op, ctrl: *Control) void {
                    self.stop_callback.deinit();
                    self.control = null;
                    ctrl.releaseRef();
                    self.receiver.complete(&self.result);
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
    comptime diagnostics.requireScopeToken(Token, "spawnFuture");
    const Future = SpawnFuture(S, Token);
    const Control = Future.Implementation.SharedControl;

    var association = token.tryAssociate();
    if (!association.isEngaged()) {
        // A stopped future is a successful handoff. Errors below instead
        // leave ownership with the caller, just like a failed spawn.
        var rejected = sender;
        c.discardSender(&rejected);
        return .{ .inner = .{ .control = null } };
    }
    errdefer association.deinit();

    const E = @import("../execution/environment.zig").Normalize(@TypeOf(env));
    const normalized = @import("../execution/environment.zig").normalize(env);
    const allocator = try normalized.getAllocator();

    const wrapped = token.wrap(sender);
    const Wrapped = @TypeOf(wrapped);
    const Inner = types.WithStopToken(Wrapped);
    const Association = @TypeOf(association);

    const Node = struct {
        control: Control,
        env: @TypeOf(env),
        association: Association,
        operation: Connection(Inner, *@This()) = undefined,
        const Self = @This();

        pub fn getEnv(self: *Self) E {
            return @import("../execution/environment.zig").normalize(self.env);
        }
        pub fn setValue(self: *Self, result: anyerror!c.ValueRef(Wrapped.Values)) void {
            const values = result catch |err| return self.completeBackground(.{ .err = err });
            self.completeBackground(.{ .value = c.moveValue(values) });
        }
        pub fn setStopped(self: *Self) void {
            self.completeBackground(.stopped);
        }

        fn completeBackground(self: *Self, result: c.Completion(Wrapped.Values)) void {
            self.control.result = result;
            c.cleanupOperation(&self.operation, Cleaned{ .node = self });
        }

        const Cleaned = struct {
            node: *Self,
            pub fn run(self: @This()) void {
                const node = self.node;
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
        };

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
    c.connectInto(&node.operation, &inner, node);
    node.operation.start(); // May complete inline; consumer ref (refs >= 1) keeps node alive.
    return .{ .inner = .{ .control = &node.control } };
}
