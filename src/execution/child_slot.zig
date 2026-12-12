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
    const Op = receiver_mod.OperationOf(S, R);
    return struct {
        op: Op = undefined,
        connected: bool = false,
        const Self = @This();

        pub const Operation = Op;
        pub const needs_cleanup = cleanup_mod.needsCleanup(Op);

        pub fn connect(self: *Self, sender: S, r: anytype) void {
            std.debug.assert(!self.connected);
            receiver_mod.connectChild(&self.op, sender, r);
            self.connected = true;
        }

        pub fn start(self: *Self) void {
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
