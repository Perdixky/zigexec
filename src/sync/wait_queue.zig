//! Allocation-free asynchronous waiter queue, lock-free post-unlock completion
//! batching, and generic mutex-guarded wait operation.
const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");

pub const Outcome = enum { success, closed, stopped };

pub const Node = struct {
    link: std.DoublyLinkedList.Node = .{},
    // Channel transfer storage is initialized by attach before parking.
    slot: *anyopaque = undefined,
    slot_is_optional: bool = false,
    queued: bool = false,
    outcome: Outcome = undefined,
    complete: *const fn (*Node) void,
};

pub const Queue = struct {
    list: std.DoublyLinkedList = .{},

    pub fn isEmpty(self: Queue) bool {
        return self.list.first == null;
    }
    pub fn append(self: *Queue, node: *Node) void {
        node.queued = true;
        self.list.append(&node.link);
    }
    pub fn remove(self: *Queue, node: *Node) void {
        self.list.remove(&node.link);
        node.queued = false;
        node.link = .{};
    }
    pub fn pop(self: *Queue) ?*Node {
        const link = self.list.first orelse return null;
        const node: *Node = @fieldParentPtr("link", link);
        self.remove(node);
        return node;
    }
};

pub const Batch = struct {
    // Cancellable waiters need both links. Once detached, dispatch only
    // appends and pops in order, so it can reuse just the forward link.
    first: ?*Link = null,
    last: ?*Link = null,

    const Link = std.DoublyLinkedList.Node;
    const max_inline_depth: usize = 16;
    const Frame = struct {
        batch: *Batch,
        depth: usize,
    };
    threadlocal var active: ?*Frame = null;

    /// Detach any enclosing batch trampoline while entering a blocking wait
    /// (such as a nested syncWait) so completions started inside the nested
    /// wait never queue behind the suspended outer callback.
    pub fn suspendActive() ?*Frame {
        const previous = active;
        active = null;
        return previous;
    }
    pub fn restoreActive(previous: ?*Frame) void {
        active = previous;
    }

    pub fn add(self: *Batch, node: *Node, outcome: Outcome) void {
        node.outcome = outcome;
        const link = &node.link;
        link.next = null;
        if (self.last) |last| last.next = link else self.first = link;
        self.last = link;
    }

    fn drain(self: *Batch) void {
        while (self.first) |link| {
            // Detach before completion, which may reclaim or requeue the node.
            self.first = link.next;
            if (self.first == null) self.last = null;
            const node: *Node = @fieldParentPtr("link", link);
            node.complete(node);
        }
    }

    pub fn run(self: Batch) void {
        var batch = self;
        const first = self.first orelse return;
        if (active) |current| {
            if (current.depth >= max_inline_depth) {
                const target = current.batch;
                if (target.last) |last| last.next = first else target.first = first;
                target.last = self.last;
                return;
            }
            current.depth += 1;
            defer current.depth -= 1;
            batch.drain();
            return;
        }
        var frame: Frame = .{ .batch = &batch, .depth = 1 };
        active = &frame;
        defer active = null;
        batch.drain();
    }
};

/// Spec admits a request with the resource mutex held. Wait calls `attach`
/// only when parking the node. Once dequeued, the outcome is fixed and
/// cancellation is inert. `result` returns a tuple in stable storage.
pub fn Wait(comptime Spec: type) type {
    return struct {
        spec: Spec,
        pub const Values = Spec.Values;
        pub const needs_discard = @hasDecl(Spec, "discard") and @TypeOf(Spec.discard) != @TypeOf(null);
        pub fn discard(self: *Self) void {
            if (needs_discard) self.spec.discard();
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const stoppable = @FieldType(c.EnvOf(R), "stop_token") != c.NeverStopToken;
            return struct {
                spec: Spec,
                receiver: c.TypedReceiver(Values, R),
                node: Node = .{ .complete = complete },
                callback: c.StopCallbackFor(R) = .{},
                canceled: bool = false,
                started: StartGuard = .{},
                const Op = @This();

                fn admitLocked(self: *Op, batch: *Batch) void {
                    if (!self.spec.tryAdmit(&self.node, batch)) {
                        if (@hasDecl(Spec, "attach")) self.spec.attach(&self.node);
                        self.spec.waitQueue().append(&self.node);
                    }
                }

                pub fn reset(self: *Op) void {
                    self.node = .{ .complete = complete };
                    self.canceled = false;
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    const token = self.receiver.getEnv().stop_token;
                    if (token.stopRequested()) return self.receiver.setStopped();
                    const mutex = self.spec.mutex();
                    var batch: Batch = .{};
                    // Unstoppable waits never register a stop callback, so a single lock suffices.
                    if (!stoppable or !token.stopPossible()) {
                        mutex.lock();
                        self.admitLocked(&batch);
                        mutex.unlock();
                        return batch.run();
                    }
                    // Uncontended fast path: skip StopCallback registration when
                    // the operation can be admitted immediately without queueing.
                    mutex.lock();
                    const immediate = self.spec.tryAdmit(&self.node, &batch);
                    mutex.unlock();
                    if (immediate) return batch.run();

                    self.callback.init(token, self, cancel);
                    mutex.lock();
                    if (self.canceled) batch.add(&self.node, .stopped) else self.admitLocked(&batch);
                    mutex.unlock();
                    batch.run();
                }

                fn cancel(ptr: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    const mutex = self.spec.mutex();
                    var batch: Batch = .{};
                    mutex.lock();
                    self.canceled = true;
                    if (self.node.queued) {
                        self.spec.waitQueue().remove(&self.node);
                        batch.add(&self.node, .stopped);
                    }
                    mutex.unlock();
                    batch.run();
                }

                fn complete(node: *Node) void {
                    const self: *Op = @fieldParentPtr("node", node);
                    self.callback.deinit();
                    if (node.outcome == .stopped) return self.receiver.setStopped();
                    const output = self.spec.result(node.outcome) catch |err| return self.receiver.setValue(err);
                    self.receiver.setValue(output);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .spec = self.spec, .receiver = .init(receiver) };
        }
    };
}

test "reentrant batches stay in FIFO order beyond the inline depth limit" {
    const depth_limit = Batch.max_inline_depth;
    const count = depth_limit + 3;
    const State = struct {
        entries: [count]Entry = undefined,
        order: [count]usize = undefined,
        visited: usize = 0,
        depth: usize = 0,
        peak_depth: usize = 0,

        const Self = @This();
        const Entry = struct {
            node: Node = .{ .complete = complete },
            state: *Self,
            index: usize,

            fn complete(node: *Node) void {
                const entry: *Entry = @fieldParentPtr("node", node);
                const state = entry.state;
                state.order[state.visited] = entry.index;
                state.visited += 1;
                state.depth += 1;
                defer state.depth -= 1;
                state.peak_depth = @max(state.peak_depth, state.depth);
                if (entry.index + 1 < depth_limit) state.run(entry.index + 1, 1);
                if (entry.index + 1 == depth_limit) {
                    state.run(depth_limit, 2);
                    state.run(depth_limit + 2, 1);
                }
            }
        };

        fn run(self: *Self, first: usize, n: usize) void {
            var batch: Batch = .{};
            for (self.entries[first..][0..n]) |*entry| batch.add(&entry.node, .success);
            batch.run();
        }
    };
    var state: State = .{};
    for (&state.entries, 0..) |*entry, i| entry.* = .{ .state = &state, .index = i };
    state.run(0, 1);
    try std.testing.expectEqual(count, state.visited);
    try std.testing.expectEqual(depth_limit, state.peak_depth);
    for (state.order, 0..) |actual, i| try std.testing.expectEqual(i, actual);
}
