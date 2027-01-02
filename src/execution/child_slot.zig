//! Comptime-specialized child ownership slots for combinator operations.
//!
//! - `ConnectedChild(S, R)`: manages a `ChildOf(S, R)` that may be
//!   connected lazily, retired early before outer cleanup, or cleaned up after
//!   being connected without ever starting. Idempotent `deinit()` prevents
//!   double-cleanup after early retirement.
//! - `DeferredChild(S, R)`: shares mutually-exclusive storage between an
//!   unconnected `sender: S` and its connected `ChildOf(S, R)`. Discards
//!   the sender if never connected, or cleans up the operation if connected.
const std = @import("std");
const operation_contract = @import("../protocol/operation.zig");
const sender_contract = @import("../protocol/sender.zig");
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
    const Op = operation_contract.ChildOf(S, R);
    const rebuild = lifetime == .retiring and receiver_mod.isRepeated(R) and operation_contract.hasDeinit(Op);
    const may_consume = rebuild and sender_contract.senderNeedsDiscard(S);
    return struct {
        op: Op = undefined,
        connected: bool = false,
        saved: if (rebuild) struct { sender: if (may_consume) ?S else S, receiver: R } else void = if (rebuild) undefined else {},
        const Self = @This();

        pub const Operation = Op;

        pub fn connect(self: *Self, sender: S, r: anytype) void {
            std.safety.assert(!self.connected);
            if (rebuild) self.saved = .{
                .sender = if (may_consume and cleanup_mod.transfersResources(sender)) null else sender,
                .receiver = r,
            };
            receiver_mod.connectChild(&self.op, sender, r);
            self.connected = true;
        }

        pub fn start(self: *Self) void {
            if (may_consume and !self.connected) return self.saved.receiver.setStopped();
            std.safety.assert(self.connected);
            self.op.start();
        }

        pub fn isConnected(self: *const Self) bool {
            return self.connected;
        }

        const Release = cleanup_mod.Visit(*Self, .deinit, &.{Op}, take);
        pub const deinit = if (operation_contract.hasDeinit(Op)) Release.run else null;
        fn take(self: *Self, comptime _: usize) ?*Op {
            if (!self.connected) return null;
            self.connected = false;
            return &self.op;
        }

        const Reset = if (lifetime == .dynamic) Release else cleanup_mod.Visit(*Self, .reset, &.{Op}, prepare);
        // A dynamic slot must become vacant even if its child has no hooks.
        pub const reset = if (lifetime == .dynamic or rebuild or operation_contract.hasReset(Op)) Reset.run else null;
        fn restore(self: *Self) void {
            const sender = if (may_consume) self.saved.sender orelse return else self.saved.sender;
            self.connect(sender, self.saved.receiver);
        }
        fn prepare(self: *Self, comptime _: usize) ?*Op {
            if (rebuild and !self.connected) {
                self.restore();
                return null;
            }
            return if (self.connected) &self.op else null;
        }
    };
}

pub fn DeferredChild(comptime S: type, comptime R: type) type {
    const Op = operation_contract.ChildOf(S, R);
    const needs_discard = sender_contract.senderNeedsDiscard(S);
    return struct {
        storage: union {
            sender: S,
            op: Op,
        } = undefined,
        state: State = .empty,
        const Self = @This();
        const State = enum(u8) { empty, pending, connected };

        pub const Operation = Op;

        pub fn initPending(sender: S) Self {
            return .{ .storage = .{ .sender = sender }, .state = .pending };
        }

        pub fn setPending(self: *Self, sender: S) void {
            std.safety.assert(self.state == .empty);
            self.storage = .{ .sender = sender };
            self.state = .pending;
        }

        pub fn connect(self: *Self, r: anytype) void {
            std.safety.assert(self.state == .pending);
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
            std.safety.assert(self.state == .connected);
            self.storage.op.start();
        }

        const Release = cleanup_mod.Visit(*Self, .deinit, &.{Op}, take);
        pub const deinit = if (needs_discard or operation_contract.hasDeinit(Op)) Release.run else null;
        fn take(self: *Self, comptime _: usize) ?*Op {
            const state = self.state;
            self.state = .empty;
            switch (state) {
                .empty => {},
                .pending => cleanup_mod.discardSender(&self.storage.sender),
                .connected => return &self.storage.op,
            }
            return null;
        }
    };
}

/// A one-shot operation with no destructor is dead at completion. Reuse its
/// space for a delayed value. Keep separate storage when cleanup or reset still
/// needs the child. Only the child itself may publish into this slot.
pub fn Handoff(comptime Child: type, comptime Result: type, comptime repeated: bool) type {
    if (!repeated and !operation_contract.hasDeinit(Child)) return union {
        child: Child,
        result: Result,

        pub fn save(self: *@This(), value: Result) void {
            self.* = .{ .result = value };
        }
    };
    return struct {
        child: Child,
        result: Result = undefined,
        pub const deinit = cleanup_mod.ForwardChild(@This()).deinit;
        pub const reset = cleanup_mod.ForwardChild(@This()).reset;

        pub fn save(self: *@This(), value: Result) void {
            self.result = value;
        }
    };
}
