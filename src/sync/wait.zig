const ex = @import("../root.zig");
pub const Mutex = @import("../detail/sync.zig").Mutex;

pub const Outcome = enum { success, closed, stopped };

pub const Node = struct {
    previous: ?*Node = null,
    next: ?*Node = null,
    queue: ?*Queue = null,
    data: ?*anyopaque = null,
    outcome: Outcome = undefined,
    complete: *const fn (*Node) void,
};

pub const Queue = struct {
    head: ?*Node = null,
    tail: ?*Node = null,

    pub fn append(self: *Queue, node: *Node) void {
        node.queue = self;
        node.previous = self.tail;
        node.next = null;
        if (self.tail) |tail| tail.next = node else self.head = node;
        self.tail = node;
    }
    pub fn remove(self: *Queue, node: *Node) void {
        if (node.previous) |previous| previous.next = node.next else self.head = node.next;
        if (node.next) |next| next.previous = node.previous else self.tail = node.previous;
        node.queue = null;
        node.next = null;
        node.previous = null;
    }
    pub fn pop(self: *Queue) ?*Node {
        const node = self.head orelse return null;
        self.remove(node);
        return node;
    }
};

pub const Batch = struct {
    head: ?*Node = null,
    tail: ?*Node = null,

    pub fn add(self: *Batch, node: *Node, outcome: Outcome) void {
        node.outcome = outcome;
        if (self.tail) |tail| tail.next = node else self.head = node;
        self.tail = node;
    }
    pub fn run(self: Batch) void {
        var next = self.head;
        while (next) |node| {
            next = node.next;
            node.complete(node);
        }
    }
};

/// Spec admits a request with the resource mutex held. Once the node leaves
/// its waiting queue the outcome has been selected and cancellation is inert.
pub fn Wait(comptime Spec: type) type {
    return struct {
        spec: Spec,
        pub const Values = Spec.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                spec: Spec,
                receiver: ex.TypedReceiver(Values, R),
                node: Node = .{ .complete = complete },
                callback: ex.StopCallbackFor(R) = .{},
                canceled: bool = false,
                output: Values = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    const token = self.receiver.getEnv().stop_token;
                    self.callback.init(token, self, cancel);
                    const mutex = self.spec.mutex();
                    var batch: Batch = .{};
                    mutex.lock();
                    if (self.canceled) batch.add(&self.node, .stopped) else self.spec.admit(&self.node, &batch);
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
