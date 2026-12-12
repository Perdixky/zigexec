//! Allocation-free asynchronous waiter queue, lock-free post-unlock completion
//! batching, and generic mutex-guarded wait operation.
const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");

pub const Outcome = enum { success, closed, stopped };

pub const Node = struct {
    link: std.DoublyLinkedList.Node = .{},
    queue: ?*Queue = null,
    data: ?*anyopaque = null,
    outcome: Outcome = undefined,
    complete: *const fn (*Node) void,
};

pub const Queue = struct {
    list: std.DoublyLinkedList = .{},

    pub fn isEmpty(self: Queue) bool {
        return self.list.first == null;
    }
    pub fn append(self: *Queue, node: *Node) void {
        node.queue = self;
        self.list.append(&node.link);
    }
    pub fn remove(self: *Queue, node: *Node) void {
        self.list.remove(&node.link);
        node.queue = null;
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
    list: std.DoublyLinkedList = .{},

    const max_inline_depth: usize = 16;
    const Frame = struct {
        list: *std.DoublyLinkedList,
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
        self.list.append(&node.link);
    }

    fn drain(list: *std.DoublyLinkedList) void {
        while (list.popFirst()) |link| {
            link.* = .{};
            const node: *Node = @fieldParentPtr("link", link);
            node.complete(node);
        }
    }

    pub fn run(self: Batch) void {
        var list = self.list;
        if (list.first == null) return;
        if (active) |current| {
            if (current.depth >= max_inline_depth) {
                current.list.concatByMoving(&list);
                return;
            }
            current.depth += 1;
            defer current.depth -= 1;
            drain(&list);
            return;
        }
        var frame: Frame = .{ .list = &list, .depth = 1 };
        active = &frame;
        defer active = null;
        drain(&list);
    }
};

/// Spec admits a request with the resource mutex held. Once the node leaves
/// its waiting queue the outcome has been selected and cancellation is inert.
pub fn Wait(comptime Spec: type) type {
    return struct {
        spec: Spec,
        pub const Values = Spec.Values;
        pub const can_error = if (@hasDecl(Spec, "can_error")) Spec.can_error else true;
        pub const one_shot = if (@hasDecl(Spec, "one_shot")) Spec.one_shot else false;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const stoppable = @FieldType(c.EnvOf(R), "stop_token") != c.NeverStopToken;
            return struct {
                spec: Spec,
                receiver: c.TypedReceiver(Values, R),
                node: Node = .{ .complete = complete },
                callback: c.StopCallbackFor(R) = .{},
                canceled: bool = false,
                output: Values = undefined,
                started: StartGuard = .{},
                const Op = @This();

                fn admitLocked(self: *Op, batch: *Batch) void {
                    if (!self.spec.tryAdmit(&self.node, batch)) {
                        self.spec.waitQueue().append(&self.node);
                    }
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
                    if (self.node.queue) |queue| {
                        queue.remove(&self.node);
                        batch.add(&self.node, .stopped);
                    }
                    mutex.unlock();
                    batch.run();
                }

                fn complete(node: *Node) void {
                    const self: *Op = @fieldParentPtr("node", node);
                    self.callback.deinit();
                    if (node.outcome == .stopped) return self.receiver.setStopped();
                    self.output = self.spec.result(node.outcome) catch |err| return self.receiver.setError(err);
                    self.receiver.setValue(&self.output);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .spec = self.spec, .receiver = .init(receiver) };
            if (@hasDecl(Spec, "attach")) out.spec.attach(&out.node);
        }
    };
}
