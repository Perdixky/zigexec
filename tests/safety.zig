//! Each process must panic at the intended check, before any invalid access.
const std = @import("std");
const ex = @import("zigexec");
const connections = ex.execution.connect;
const tokens = ex.protocol.stop_token;

var expected: ?[]const u8 = null;
pub const panic = std.debug.FullPanic(checkPanic);
fn checkPanic(message: []const u8, _: ?usize) noreturn {
    if (expected) |needle| {
        if (std.mem.find(u8, message, needle) != null) std.process.exit(0);
    }
    std.debug.print("unexpected panic: {s}\n", .{message});
    std.process.exit(1);
}

const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: anyerror!ex.Values(.{})) void {}
    pub fn setStopped(_: *@This()) void {}
};

fn ignore(_: *anyopaque) void {}

fn checkIoCopy(name: []const u8) !void {
    // No reactor is running. Requests stay in the remote inbox, so the
    // safety suite can exercise both publication orders without kernel I/O.
    var ctx: ex.IoUring = .{ .allocator = std.heap.page_allocator, .ring = undefined, .wake_fd = -1 };
    ctx.pinned.bind();
    if (std.mem.eql(u8, name, "copy-io-context")) {
        var copy = ctx;
        expected = std.safety.pinned_messages.mismatch;
        _ = copy.getScheduler();
    } else if (std.mem.eql(u8, name, "copy-io-pool")) {
        const Handler = struct {
            pub fn onBytes(_: @This(), _: []const u8) ex.Just(.{bool}) {
                return ex.just(true);
            }
        };
        var pool: ex.IoUring.ProvidedBufferPool = .{
            .br = undefined,
            .data = &.{},
            .slots = &.{},
            .context = &ctx,
            .group = 1,
            .multishot = false,
            .allocator = ctx.allocator,
        };
        const loop: ex.IoUring.RecvLoop = .{ .pool = &pool, .fd = -1 };
        _ = loop.run(Handler{});
        const copy = pool;
        expected = std.safety.pinned_messages.mismatch;
        _ = copy.perConnectionLimit();
    } else if (std.mem.eql(u8, name, "copy-io-request") or std.mem.eql(u8, name, "copy-io-canceled-request")) {
        const Handler = struct {
            fn complete(_: *anyopaque, _: ex.io.Result) void {
                unreachable;
            }
        };
        var request: ex.IoUring.Request = .{
            .description = .nop,
            .context = &ctx,
            .complete = Handler.complete,
            .cancellable = true,
        };
        const cancel_first = std.mem.eql(u8, name, "copy-io-canceled-request");
        if (cancel_first) ctx.cancel(&request) else ctx.submit(&request);
        var copy = request;
        expected = std.safety.pinned_messages.mismatch;
        if (cancel_first) ctx.submit(&copy) else ctx.cancel(&copy);
    } else return error.UnknownCase;
}

// An invalid sender that signals its receiver while the operation is still
// being constructed. Its parent may already have started.
const Premature = struct {
    channel: enum { value, failure, stopped },
    pub const Values = ex.Values(.{});

    pub fn Operation(comptime _: type) type {
        return struct {
            pub fn start(_: *@This()) void {}
        };
    }
    pub fn connectInto(self: Premature, out: anytype, target: anytype) void {
        out.* = .{};
        switch (self.channel) {
            .value => target.setValue(@as(error{}!Values, .{})),
            .failure => target.setValue(@as(error{Early}!Values, error.Early)),
            .stopped => target.setStopped(),
        }
    }
    fn create() Premature {
        return .{ .channel = .value };
    }
};

// Keep storage live so the test observes the protocol violation itself.
// A real receiver is free to release this allocation in the terminal call.
const ReadAfterCompletion = struct {
    pub const Values = ex.Values(.{});
    pub fn Operation(comptime R: type) type {
        return struct {
            receiver: ex.execution.receiver.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                defer _ = self.receiver.getEnv();
                self.receiver.setValue(.{});
            }
        };
    }
    pub fn connectInto(_: @This(), out: anytype, target: anytype) void {
        out.* = .{ .receiver = .init(target) };
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const name = args.next() orelse return error.MissingCase;
    var sender = ex.just(.{});
    var receiver: Receiver = .{};
    var op: connections.Connection(@TypeOf(sender), *Receiver) = undefined;
    connections.connectInto(&op, &sender, &receiver);
    if (std.mem.eql(u8, name, "copy-connection")) {
        var copy = op;
        expected = std.safety.pinned_messages.mismatch;
        copy.start();
    } else if (std.mem.eql(u8, name, "cleanup-copy")) {
        var permit: ex.sync.Semaphore.Permit = .{};
        var task = permit.move().hold();
        var original: connections.Connection(@TypeOf(task), *Receiver) = undefined;
        connections.connectInto(&original, &task, &receiver);
        var copy = original;
        expected = std.safety.pinned_messages.mismatch;
        ex.execution.cleanup.cleanupOperation(&copy);
    } else if (std.mem.eql(u8, name, "double-start")) {
        op.start();
        expected = "expected connection to be ready, found completed";
        op.start();
    } else if (std.mem.eql(u8, name, "start-while-pending")) {
        var loop: ex.RunLoop = .{};
        var task = ex.schedule(loop.getScheduler());
        var pending: connections.Connection(@TypeOf(task), *Receiver) = undefined;
        connections.connectInto(&pending, &task, &receiver);
        pending.start();
        expected = "expected connection to be ready, found started";
        pending.start();
    } else if (std.mem.eql(u8, name, "cleanup-while-pending")) {
        var loop: ex.RunLoop = .{};
        var task = ex.schedule(loop.getScheduler());
        var pending: connections.Connection(@TypeOf(task), *Receiver) = undefined;
        connections.connectInto(&pending, &task, &receiver);
        pending.start();
        expected = "expected connection to be ready or completed, found started";
        ex.execution.cleanup.cleanupOperation(&pending);
    } else if (std.mem.eql(u8, name, "double-cleanup")) {
        op.start();
        ex.execution.cleanup.cleanupOperation(&op);
        expected = "expected connection to be ready or completed, found retired";
        ex.execution.cleanup.cleanupOperation(&op);
    } else if (std.mem.eql(u8, name, "start-after-cleanup")) {
        ex.execution.cleanup.cleanupOperation(&op);
        expected = "expected connection to be ready, found retired";
        op.start();
    } else if (std.mem.eql(u8, name, "completion-after-cleanup")) {
        ex.execution.cleanup.cleanupOperation(&op);
        expected = "expected connection to be started, found retired";
        op.state.setStopped();
    } else if (std.mem.eql(u8, name, "env-after-completion")) {
        var invalid: ReadAfterCompletion = .{};
        var late: connections.Connection(ReadAfterCompletion, *Receiver) = undefined;
        connections.connectInto(&late, &invalid, &receiver);
        expected = "expected connection to be ready or started, found completed";
        late.start();
    } else if (std.mem.eql(u8, name, "child-env-after-completion")) {
        var work = ex.whenAll(.{ ReadAfterCompletion{}, ex.just(.{}) });
        var late: connections.Connection(@TypeOf(work), *Receiver) = undefined;
        connections.connectInto(&late, &work, &receiver);
        expected = "expected child operation to be ready or started, found completed";
        late.start();
    } else if (std.mem.eql(u8, name, "env-after-cleanup")) {
        op.start();
        ex.execution.cleanup.cleanupOperation(&op);
        expected = "expected connection to be ready or started, found retired";
        _ = op.state.getEnv();
    } else if (std.mem.eql(u8, name, "reset-pending-child") or std.mem.eql(u8, name, "cleanup-pending-child")) {
        var loop: ex.RunLoop = .{};
        const task = ex.schedule(loop.getScheduler());
        var child: ex.protocol.operation.ChildOf(@TypeOf(task), *Receiver) = undefined;
        ex.execution.receiver.connectChild(&child, task, &receiver);
        child.start();
        expected = "expected child operation to be ready or completed, found started";
        if (std.mem.eql(u8, name, "reset-pending-child"))
            ex.execution.cleanup.resetOperation(&child)
        else
            ex.execution.cleanup.cleanupOperation(&child);
    } else if (std.mem.eql(u8, name, "copy-child")) {
        var child: ex.protocol.operation.ChildOf(@TypeOf(sender), *Receiver) = undefined;
        ex.execution.receiver.connectChild(&child, ex.just(.{}), &receiver);
        var copy = child;
        expected = std.safety.pinned_messages.mismatch;
        copy.start();
    } else if (std.mem.eql(u8, name, "completion-before-start")) {
        var invalid: Premature = .{ .channel = .stopped };
        var early: connections.Connection(Premature, *Receiver) = undefined;
        expected = "expected connection to be started, found ready";
        connections.connectInto(&early, &invalid, &receiver);
    } else if (std.mem.eql(u8, name, "child-before-start")) {
        // The predecessor has completed, so the outer connection is started.
        const work = ex.just(.{}).letValue(Premature.create, .{});
        expected = "expected child operation to be started, found ready";
        _ = try work.syncWait(.{});
    } else if (std.mem.eql(u8, name, "child-error-before-start")) {
        const invalid: Premature = .{ .channel = .failure };
        const work = ex.sequence(.{ ex.just(.{}), invalid });
        expected = "expected child operation to be started, found ready";
        _ = try work.syncWait(.{});
    } else if (std.mem.eql(u8, name, "double-completion")) {
        op.start();
        expected = "expected connection to be started, found completed";
        op.state.setStopped();
    } else if (std.mem.eql(u8, name, "copy-callback")) {
        var source: tokens.StopSource = .{};
        var callback: tokens.StopCallback = .{};
        callback.init(source.token(), &source, ignore);
        var copy = callback;
        expected = std.safety.pinned_messages.mismatch;
        copy.deinit();
    } else if (std.mem.startsWith(u8, name, "copy-io-")) {
        try checkIoCopy(name);
    } else if (std.mem.eql(u8, name, "copy-worker")) {
        const Job = struct {
            pub const Values = ex.Values(.{});
            pub fn run(_: @This()) !Values {
                return .{};
            }
        };
        var worker = try ex.io.Worker.init(std.heap.page_allocator, 1, 1);
        _ = ex.io.Worker.job(&worker, Job{});
        var copy = worker;
        expected = std.safety.pinned_messages.mismatch;
        copy.deinit();
    } else if (std.mem.eql(u8, name, "copy-file")) {
        var owner: ex.fs.File(*u8) = .{};
        var context: u8 = 0;
        owner.adopt(&context, 0);
        var copy = owner;
        expected = std.safety.pinned_messages.mismatch;
        _ = copy.view();
    } else if (std.mem.eql(u8, name, "move-published-channel")) {
        var channel = try ex.sync.Channel(u8).init(std.heap.page_allocator, 1);
        _ = channel.producer();
        expected = std.safety.pinned_messages.mismatch;
        _ = channel.move();
    } else if (std.mem.eql(u8, name, "read-moved-frame")) {
        var frame: ex.net.OwnedReceive(void) = .{};
        _ = frame.move();
        expected = "expected handle to be live, found moved";
        _ = frame.frame();
    } else if (std.mem.eql(u8, name, "escaping-token")) {
        const Escape = struct {
            fn body(token: ex.AsyncScopeToken) ex.Just(.{ex.AsyncScopeToken}) {
                return ex.just(token);
            }
        };
        const escape = ex.just(.{}).letAsyncScope(Escape.body, .{});
        expected = "result points into retiring operation storage";
        _ = try escape.syncWait(.{ .allocator = std.heap.page_allocator });
    } else if (std.mem.eql(u8, name, "double-move")) {
        var lease: ex.net.BufferLease = .{};
        _ = lease.move();
        expected = "expected handle to be live, found moved";
        _ = lease.move();
    } else if (std.mem.eql(u8, name, "read-released")) {
        var storage: [1]u8 = .{0};
        var pool = ex.net.BufferPool.init(std.heap.page_allocator, .{});
        var lease = try pool.dupe(&storage);
        lease.release();
        pool.deinit();
        expected = "expected handle to be live, found released";
        _ = lease.bytes();
    } else if (std.mem.eql(u8, name, "escaping-slice")) {
        var storage: [4]u8 = @splat(0);
        const item: union(enum) { payload: ?[]const u8, empty } = .{ .payload = storage[1..] };
        expected = "result points into retiring operation storage";
        ex.execution.ownership.assertDetached(&.{item}, &storage);
    } else return error.UnknownCase;
    return error.ExpectedSafetyPanic;
}
