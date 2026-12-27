//! Comptime-specialized child ownership slots for combinator operations.
//!
//! - `ConnectedChild(S, R)`: manages an `OperationOf(S, R)` that may be
//!   connected lazily, retired early before outer cleanup, or cleaned up after
//!   being connected without ever starting. Idempotent `cleanup()` prevents
//!   double-cleanup after early retirement.
//! - `DeferredChild(S, R)`: shares mutually-exclusive storage between an
//!   unconnected `sender: S` and its connected `OperationOf(S, R)`. Discards
//!   the sender if never connected, or cleans up the operation if connected.
const std = @import("std");
const receiver_mod = @import("receiver.zig");
const cleanup_mod = @import("cleanup.zig");

pub fn ConnectedChild(comptime S: type, comptime R: type) type {
    return ChildSlot(S, R, .fixed);
}

/// A new sender is supplied at start or by a factory each round.
pub fn DynamicChild(comptime S: type, comptime R: type) type {
    return ChildSlot(S, R, .dynamic);
}

/// Explicit retirement boundaries release the child before publishing a
/// result. Only a retired child needs to be constructed again on reset.
pub fn RetiringChild(comptime S: type, comptime R: type) type {
    return ChildSlot(S, R, .retiring);
}

fn ChildSlot(comptime S: type, comptime R: type, comptime lifetime: enum { fixed, dynamic, retiring }) type {
    const Op = receiver_mod.OperationOf(S, R);
    const rebuild = lifetime == .retiring and receiver_mod.isRepeated(R) and cleanup_mod.needsCleanup(Op);
    const may_consume = rebuild and cleanup_mod.senderNeedsDiscard(S);
    return struct {
        op: Op = undefined,
        connected: bool = false,
        saved: if (rebuild) struct { sender: if (may_consume) ?S else S, receiver: R } else void = if (rebuild) undefined else {},
        const Self = @This();

        pub const Operation = Op;
        pub const deinit_kind = cleanup_mod.deinitKind(Op);
        pub const needs_cleanup = deinit_kind != .none;

        pub fn connect(self: *Self, sender: S, r: anytype) void {
            std.debug.assert(!self.connected);
            if (rebuild) self.saved = .{
                .sender = if (may_consume and cleanup_mod.transfersResources(sender)) null else sender,
                .receiver = r,
            };
            receiver_mod.connectChild(&self.op, sender, r);
            self.connected = true;
        }

        pub fn start(self: *Self) void {
            if (may_consume and !self.connected) return self.saved.receiver.setStopped();
            std.debug.assert(self.connected);
            self.op.start();
        }

        pub fn isConnected(self: *const Self) bool {
            return self.connected;
        }

        pub fn cleanup(self: *Self, continuation: anytype) void {
            if (!self.connected) return continuation.run();
            self.connected = false;
            cleanup_mod.cleanupOperation(&self.op, continuation);
        }

        pub fn retire(self: *Self, after: anytype) void {
            if (!needs_cleanup) return after.run();
            self.cleanup(after);
        }

        const asynchronous = if (lifetime == .dynamic) deinit_kind == .async_cleanup else cleanup_mod.resetKind(Op) == .async_cleanup;
        pub const reset = if (asynchronous) resetAsync else resetSync;
        fn restore(self: *Self) void {
            const sender = if (may_consume) self.saved.sender orelse return else self.saved.sender;
            self.connect(sender, self.saved.receiver);
        }
        fn resetSync(self: *Self) void {
            if (lifetime == .dynamic) return self.cleanup(cleanup_mod.CleanupContinuation.noop);
            if (rebuild and !self.connected) return self.restore();
            if (self.connected) cleanup_mod.resetOperationSync(&self.op);
        }
        fn resetAsync(self: *Self, after: cleanup_mod.CleanupContinuation) void {
            if (lifetime == .dynamic) return self.cleanup(after);
            if (rebuild and !self.connected) {
                self.restore();
                return after.run();
            }
            if (!self.connected) return after.run();
            cleanup_mod.resetOperation(&self.op, after);
        }
    };
}

pub fn DeferredChild(comptime S: type, comptime R: type) type {
    const Op = receiver_mod.OperationOf(S, R);
    const needs_discard = cleanup_mod.senderNeedsDiscard(S);
    const op_needs_cleanup = cleanup_mod.needsCleanup(Op);
    return struct {
        storage: union {
            sender: S,
            op: Op,
        } = undefined,
        state: State = .empty,
        const Self = @This();
        const State = enum(u8) { empty, pending, connected };

        pub const Operation = Op;
        pub const needs_cleanup = needs_discard or op_needs_cleanup;
        pub const deinit_kind = cleanup_mod.DeinitKind.combine(cleanup_mod.deinitKind(Op), if (needs_discard) .sync else .none);

        pub fn initPending(sender: S) Self {
            return .{ .storage = .{ .sender = sender }, .state = .pending };
        }

        pub fn setPending(self: *Self, sender: S) void {
            std.debug.assert(self.state == .empty);
            self.storage = .{ .sender = sender };
            self.state = .pending;
        }

        pub fn connect(self: *Self, r: anytype) void {
            std.debug.assert(self.state == .pending);
            const sender = self.storage.sender;
            self.storage = .{ .op = undefined };
            receiver_mod.connectChild(&self.storage.op, sender, r);
            self.state = .connected;
        }

        pub fn connectAndStart(self: *Self, r: anytype) void {
            self.connect(r);
            self.storage.op.start();
        }

        pub fn start(self: *Self) void {
            std.debug.assert(self.state == .connected);
            self.storage.op.start();
        }

        pub fn cleanup(self: *Self, continuation: anytype) void {
            switch (self.state) {
                .empty => continuation.run(),
                .pending => {
                    self.state = .empty;
                    cleanup_mod.discardSender(&self.storage.sender);
                    continuation.run();
                },
                .connected => {
                    self.state = .empty;
                    cleanup_mod.cleanupOperation(&self.storage.op, continuation);
                },
            }
        }
    };
}
