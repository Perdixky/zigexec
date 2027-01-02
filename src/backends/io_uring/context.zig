//! Caller-driven io_uring reactor. The creating thread owns SQ/CQ access.
//! Submissions and cancellation may originate from any thread.
const std = @import("std");
const linux = std.os.linux;
const blocking = @import("../../detail/blocking.zig");
const submitter = @import("submission.zig");
const FixedFiles = @import("fixed_files.zig");
const Description = @import("../../io/request.zig").Description;
const IoResult = @import("../../io/request.zig").Result;
const decode = @import("completion.zig").decode;
const io = @import("../../io/root.zig");
const scheduled = @import("../../detail/scheduled.zig");
const Context = @This();
const cancellation = @import("cancellation.zig");
pub const Instant = @import("../../time/root.zig").Instant;
pub const withTimeout = @import("../../time/root.zig").withTimeout;
pub const withDeadline = @import("../../time/root.zig").withDeadline;
const run_loop = @import("../../schedulers/run_loop.zig");
const RunLoop = run_loop.RunLoop;
threadlocal var reactors: std.DoublyLinkedList = .{};
threadlocal var poll_fds: std.ArrayList(linux.pollfd) = .empty;
const Fifo = @import("../../detail/fifo.zig").Fifo;
const RequestQueue = Fifo(Request, "queue_link");
const TaskQueue = Fifo(Task, "link");
const Task = @import("../../detail/task.zig").Task;
pub const Request = @import("request.zig");
pub const ProvidedBufferPool = @import("buffer_pool.zig").Pool;
pub const RecvLoop = @import("recv_loop.zig").RecvLoop;

pub fn isReactorThread(self: *Context) bool {
    self.pinned.assertUnchanged();
    return self.owner == std.Thread.getCurrentId();
}

pub const Options = struct {
    entries: u16 = 64,
    completion_entries: ?u32 = null,
    /// Optional registered slots for stream listeners and plaintext byte
    /// streams. Close registered sockets before deinit.
    fixed_files: u16 = 0,
    /// Create the ring with SINGLE_ISSUER | DEFER_TASKRUN | COOP_TASKRUN so the
    /// kernel batches completion task work until the reactor asks for events,
    /// instead of interrupting it. Falls back to no flags if the kernel refuses.
    defer_taskrun: bool = true,
};

const UserData = struct {
    const wake: u64 = 0;
    const cancel_bit: u64 = 1;
    const cancel_all: u64 = 2; // Never a Request address: those are aligned.

    fn forCancel(request: *Request) u64 {
        return @intFromPtr(request) | cancel_bit;
    }
    fn isCancel(data: u64) bool {
        return data & cancel_bit != 0;
    }
    fn requestPtr(data: u64) *Request {
        return @ptrFromInt(data & ~cancel_bit);
    }
    fn prefetchNext(data: u64) void {
        const address = data & ~cancel_bit;
        if (address > cancel_all) @prefetch(@as(*const Request, @ptrFromInt(address)), .{ .rw = .write });
    }
};

pinned: std.safety.Pinned = .unbound,
allocator: std.mem.Allocator,
ring: linux.IoUring,
fixed_files: FixedFiles = .{},
wake_fd: linux.fd_t,
owner: ?std.Thread.Id = null,
link: std.DoublyLinkedList.Node = .{},
driving: bool = false,
mutex: blocking.Mutex = .{},
closing: std.atomic.Value(bool) = .init(false),
retirement_pins: std.atomic.Value(usize) = .init(0),
opcode_probe: ?linux.io_uring_probe = null,
provided_buffer_ring: enum { unknown, supported, unavailable } = .unknown,
multishot_recv: enum { unknown, supported, unavailable } = .unknown,
/// Edge-triggered marker for the mutex-protected remote inboxes.
/// Producers set it while holding `mutex`. The reactor clears it after detaching a batch.
inbox_pending: std.atomic.Value(bool) = .init(false),
sleeping: std.atomic.Value(bool) = .init(false),
request_inbox: RequestQueue = .{},
task_inbox: TaskQueue = .{},
cancel_inbox: std.DoublyLinkedList = .{},
stop_pending: bool = false,
watches: cancellation.Watches = .{},
// Fields below belong to the reactor thread. Remote inboxes are detached in
// batches; reentrant submissions append here without locking.
pending: RequestQueue = .{},
local_tasks: TaskQueue = .{},
local_cancels: std.DoublyLinkedList = .{},
active_count: usize = 0,
wake_armed: bool = false,
cancel_all_sent: bool = false,

pub fn init(allocator: std.mem.Allocator, options: Options) !*Context {
    if (@import("builtin").os.tag != .linux) @compileError("io_uring requires Linux");
    if (options.entries < 2 or !std.math.isPowerOfTwo(options.entries)) return error.InvalidRingSize;
    if (options.completion_entries) |count| {
        if (count < options.entries or !std.math.isPowerOfTwo(count)) return error.InvalidCompletionQueueSize;
    }
    const self = try allocator.create(Context);
    errdefer allocator.destroy(self);
    const fd_result = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(fd_result) != .SUCCESS) return error.EventFdUnavailable;
    const fd: linux.fd_t = @intCast(fd_result);
    errdefer _ = linux.close(fd);
    self.* = .{
        .allocator = allocator,
        .ring = try setupRing(options),
        .wake_fd = fd,
        .owner = std.Thread.getCurrentId(),
    };
    errdefer self.ring.deinit();
    self.fixed_files = try FixedFiles.init(self, options.fixed_files);
    errdefer self.fixed_files.deinit(allocator);
    self.pinned.bind();
    self.opcode_probe = self.ring.get_probe() catch null;
    // One ring can submit and wait in a single enter. Multiple rings share
    // a poll set, reserved here so that driving a loop cannot fail allocation.
    if (reactors.first != null) {
        try poll_fds.ensureTotalCapacity(std.heap.page_allocator, 2 * (reactors.len() + 1));
    }
    self.watches.notifier.register();
    reactors.prepend(&self.link);
    run_loop.drive = drive;
    return self;
}

fn setupRing(options: Options) !linux.IoUring {
    const preferred: u32 = if (options.defer_taskrun)
        linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN | linux.IORING_SETUP_COOP_TASKRUN
    else
        0;
    var ring = initRing(options, preferred) catch |err| switch (err) {
        error.ArgumentsInvalid => if (preferred != 0) try initRing(options, 0) else return err,
        else => return err,
    };
    errdefer ring.deinit();
    if (ring.features & linux.IORING_FEAT_NODROP == 0) return error.SystemOutdated;
    try probeCancelAny(&ring);
    return ring;
}

fn initRing(options: Options, flags: u32) !linux.IoUring {
    const count = options.completion_entries orelse return linux.IoUring.init(options.entries, flags);
    var params = std.mem.zeroInit(linux.io_uring_params, .{
        .flags = flags | linux.IORING_SETUP_CQSIZE,
        .cq_entries = count,
    });
    return linux.IoUring.init_params(options.entries, &params);
}

/// Shutdown cancels every in-flight request with one ASYNC_CANCEL_ANY (5.19+).
/// On an empty ring, a supporting kernel answers ENOENT; older ones EINVAL.
fn probeCancelAny(ring: *linux.IoUring) !void {
    const sqe = try ring.get_sqe();
    sqe.prep_cancel(0, linux.IORING_ASYNC_CANCEL_ANY);
    _ = try ring.submit_and_wait(1);
    const cqe = try ring.copy_cqe();
    if (cqe.res == -@as(i32, @backingInt(linux.E.INVAL))) return error.SystemOutdated;
}

/// Close submissions and cancel queued/in-flight work; completion still waits
/// for target AND cancellation CQEs. Safe from any thread, including the reactor.
pub fn shutdown(self: *Context) void {
    self.pinned.assertUnchanged();
    self.mutex.lock();
    self.closing.store(true, .seq_cst);
    self.mutex.unlock();
    self.wakeIfSleeping();
}

/// Drain and release the ring on its creating thread, outside its callbacks.
/// Keep the context alive until all callers of submit/cancel/shutdown return.
pub fn deinit(self: *Context) void {
    if (!self.isReactorThread() or self.driving) @panic("zigexec: deinit io_uring on its owner outside reactor callbacks");
    self.shutdown();
    while (self.turn(null, true) != .drained) {}
    std.safety.assert(self.watches.active.first == null);
    self.watches.notifier.unregister();
    reactors.remove(&self.link);
    if (reactors.first == null) run_loop.drive = null;
    if (reactors.first == reactors.last) {
        poll_fds.deinit(std.heap.page_allocator);
        poll_fds = .empty;
    }
    self.fixed_files.deinit(self.allocator);
    self.ring.deinit();
    _ = linux.close(self.wake_fd);
    const allocator = self.allocator;
    allocator.destroy(self);
}

pub const Scheduler = struct {
    context: *Context,
    pub const submit_timing = .asynchronous;
    pub const Schedule = scheduled.Schedule(Scheduler);
    pub const ScheduleNop = io.ScheduleNop(*Context);

    /// Allocation-free enqueue used by Env's type-erased start scheduler.
    pub fn submit(self: Scheduler, task: *Task) error{ContextClosed}!void {
        return self.context.submitTask(task);
    }
    /// Enqueue a reactor task. Tasks accepted before shutdown are drained.
    pub fn schedule(self: Scheduler) Schedule {
        return scheduled.schedule(self);
    }
    /// Submit a kernel IORING_OP_NOP and wait for its completion.
    pub fn scheduleNop(self: Scheduler) ScheduleNop {
        return io.scheduleNop(self.context);
    }
};
pub fn getScheduler(self: *Context) Scheduler {
    self.pinned.assertUnchanged();
    return .{ .context = self };
}

fn supports(self: *Context, description: Description) bool {
    if (self.opcode_probe) |*probe| {
        const i = @backingInt(submitter.opcode(description));
        return i < probe.ops_len and probe.ops[i].is_supported();
    }
    return true;
}

pub fn submit(self: *Context, request: *Request) void {
    self.pinned.assertUnchanged();
    request.pinned.bindOrAssertUnchanged();
    if (!self.supports(request.description)) return self.rejectRequest(request, .{ .err = error.OperationNotSupported });
    submitter.validate(request) catch |err| return self.rejectRequest(request, .{ .err = err });
    if (self.isReactorThread()) {
        if (self.closing.load(.seq_cst)) return self.rejectRequest(request, .{ .err = error.ContextClosed });
        // Fill the SQE now, while the request's cache lines are still warm from
        // connect/start; the queue drain would touch them again only after the
        // whole CQE batch. Queue instead if that could pass queued requests
        // (FIFO), if a stop is already requested (the drain reports it), or if
        // the SQ is full.
        if (self.pending.isEmpty() and request.cancel_state.load(.acquire) == @backingInt(Request.CancelState.idle)) {
            if (self.ring.get_sqe()) |sqe| return self.issue(sqe, request) else |_| {}
        }
        self.pending.append(request);
        return;
    }
    self.mutex.lock();
    if (self.closing.load(.monotonic)) {
        self.mutex.unlock();
        self.rejectRequest(request, .{ .err = error.ContextClosed });
        return;
    }
    self.request_inbox.append(request);
    const notify = self.markInboxPendingLocked();
    self.mutex.unlock();
    if (notify) self.wakeIfSleeping();
}

fn rejectRequest(self: *Context, request: *Request, result: IoResult) void {
    self.retireCancel(request);
    request.finish(result);
}

/// Keep the reactor available to retire deliveries whose work may
/// complete on a different scheduler, including during context shutdown.
pub fn pinRetirement(self: *Context) error{ContextClosed}!void {
    self.pinned.assertUnchanged();
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.closing.load(.monotonic)) return error.ContextClosed;
    _ = self.retirement_pins.fetchAdd(1, .release);
}

pub fn unpinRetirement(self: *Context) void {
    std.safety.assert(self.isReactorThread());
    _ = self.retirement_pins.fetchSub(1, .release);
}

pub fn postRetirement(self: *Context, task: *Task) void {
    self.enqueueTask(task, true) catch unreachable;
}

fn submitTask(self: *Context, task: *Task) error{ContextClosed}!void {
    return self.enqueueTask(task, false);
}

fn enqueueTask(self: *Context, task: *Task, retirement: bool) error{ContextClosed}!void {
    if (self.isReactorThread()) {
        if (!retirement and self.closing.load(.seq_cst)) return error.ContextClosed;
        self.local_tasks.append(task);
        return;
    }
    self.mutex.lock();
    if (!retirement and self.closing.load(.monotonic)) {
        self.mutex.unlock();
        return error.ContextClosed;
    }
    self.task_inbox.append(task);
    const notify = self.markInboxPendingLocked();
    self.mutex.unlock();
    if (notify) self.wakeIfSleeping();
}

/// Coalesce stop requests with all other work before waking the reactor.
/// The notifier lock protects context lifetime until this call returns.
pub fn notifyStop(self: *Context) void {
    self.pinned.assertUnchanged();
    self.mutex.lock();
    self.stop_pending = true;
    const notify = self.markInboxPendingLocked();
    self.mutex.unlock();
    if (notify) self.wakeIfSleeping();
}

fn takeInbox(self: *Context) void {
    if (!self.inbox_pending.load(.acquire)) return;
    self.mutex.lock();
    const check_stops = self.stop_pending;
    self.stop_pending = false;
    var requests = self.request_inbox;
    var tasks = self.task_inbox;
    self.request_inbox = .{};
    self.task_inbox = .{};
    while (self.cancel_inbox.popFirst()) |link| {
        link.* = .{};
        const req: *Request = @fieldParentPtr("cancel_link", link);
        req.cancel_queued = false;
        if (req.in_flight and !req.cancel_sent and !req.local_cancel_queued) {
            self.local_cancels.append(&req.cancel_link);
            req.local_cancel_queued = true;
        }
    }
    self.inbox_pending.store(false, .release);
    self.mutex.unlock();
    self.pending.appendBatch(&requests);
    self.local_tasks.appendBatch(&tasks);
    if (check_stops) self.watches.check(self);
}

fn runTasks(self: *Context) void {
    var tasks = self.local_tasks;
    self.local_tasks = .{};
    // Take one batch so reentrant submissions cannot starve kernel completions.
    while (tasks.pop()) |task| task.run(task);
}

pub fn cancel(self: *Context, request: *Request) void {
    self.pinned.assertUnchanged();
    request.pinned.bindOrAssertUnchanged();
    const idle = @backingInt(Request.CancelState.idle);
    const canceling = @backingInt(Request.CancelState.canceling);
    if (request.cancel_state.cmpxchgStrong(idle, canceling, .acq_rel, .acquire) != null) return;
    if (self.isReactorThread()) {
        if (request.in_flight and !request.cancel_sent and !request.local_cancel_queued) {
            self.local_cancels.append(&request.cancel_link);
            request.local_cancel_queued = true;
        }
        return;
    }
    self.mutex.lock();
    if (request.cancel_state.load(.acquire) == canceling) {
        self.cancel_inbox.append(&request.cancel_link);
        request.cancel_queued = true;
        const notify = self.markInboxPendingLocked();
        self.mutex.unlock();
        if (notify) self.wakeIfSleeping();
        return;
    }
    self.mutex.unlock();
}

fn retireCancel(self: *Context, request: *Request) void {
    if (!request.cancellable and request.cancel_state.load(.acquire) == @backingInt(Request.CancelState.idle)) return;
    if (request.local_cancel_queued) {
        self.local_cancels.remove(&request.cancel_link);
        request.cancel_link = .{};
        request.local_cancel_queued = false;
    }
    const prev = request.cancel_state.swap(@backingInt(Request.CancelState.done), .acq_rel);
    if (prev == @backingInt(Request.CancelState.canceling)) {
        self.mutex.lock();
        if (request.cancel_queued) {
            self.cancel_inbox.remove(&request.cancel_link);
            request.cancel_link = .{};
            request.cancel_queued = false;
        }
        self.mutex.unlock();
    }
}

fn markInboxPendingLocked(self: *Context) bool {
    // Producers already hold the inbox mutex, so a plain load/store avoids a
    // locked read-modify-write while preserving the one-wakeup edge. The
    // release publishes the linked lists to the reactor's acquire load.
    const notify = !self.inbox_pending.load(.monotonic);
    self.inbox_pending.store(true, .release);
    return notify;
}

fn wakeIfSleeping(self: *Context) void {
    if (self.sleeping.load(.seq_cst)) self.wake();
}

fn wake(self: *Context) void {
    const one: u64 = 1;
    while (true) {
        const result = linux.write(self.wake_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
        switch (linux.errno(result)) {
            .SUCCESS, .AGAIN => return, // An already-full counter is already a wakeup.
            .INTR => continue,
            else => @panic("zigexec: eventfd wake failed"),
        }
    }
}

fn drainWake(self: *Context) void {
    var value: u64 = undefined;
    while (true) {
        const result = linux.read(self.wake_fd, std.mem.asBytes(&value).ptr, @sizeOf(u64));
        switch (linux.errno(result)) {
            .SUCCESS, .INTR => continue,
            .AGAIN => return,
            else => @panic("zigexec: eventfd read failed"),
        }
    }
}

fn hasQueued(self: *Context) bool {
    return !self.pending.isEmpty() or !self.local_tasks.isEmpty() or self.inbox_pending.load(.acquire);
}

fn issue(self: *Context, sqe: *linux.io_uring_sqe, request: *Request) void {
    submitter.prepare(sqe, request);
    request.in_flight = true;
    self.active_count += 1;
}

fn finish(self: *Context, request: *Request, result: IoResult) void {
    request.in_flight = false;
    self.active_count -= 1;
    self.retireCancel(request);
    request.finish(result);
}

fn enter(self: *Context, wait: u32) void {
    // With DEFER_TASKRUN, completions are only posted while the owning thread
    // is inside io_uring_enter with GETEVENTS, so always enter. Otherwise keep
    // submit_and_wait's rule of skipping the syscall when there is no work.
    const result = if (self.ring.flags & linux.IORING_SETUP_DEFER_TASKRUN != 0)
        self.ring.enter(self.ring.flush_sq(), wait, linux.IORING_ENTER_GETEVENTS)
    else
        self.ring.submit_and_wait(wait);
    _ = result catch |err| switch (err) {
        error.SignalInterrupt => return,
        error.SystemResources, error.CompletionQueueOvercommitted => {
            std.Thread.yield() catch {};
            return;
        },
        // These indicate a corrupted/invalid ring, not per-operation I/O errors.
        // Do not release live kernel buffers by fabricating completions.
        else => std.debug.panic("zigexec: unrecoverable io_uring failure: {s}", .{@errorName(err)}),
    };
}

fn armWake(self: *Context, closing: bool, pinned: bool) void {
    // Reserve/rearm the wake poll BEFORE filling the SQ. If the SQ is full
    // (for instance while the CQ is overcommitted), fall through to enter(0)
    // and copy_cqes instead of looping without draining completions.
    if (self.wake_armed or (closing and !pinned)) return;
    if (self.ring.get_sqe()) |sqe| {
        sqe.prep_poll_add(self.wake_fd, linux.POLL.IN);
        sqe.user_data = UserData.wake;
        self.wake_armed = true;
    } else |_| {}
}

fn flushCancels(self: *Context, closing: bool) bool {
    // Cancellation has priority over new submissions under queue pressure.
    var pending_cancels = false;
    if (closing and !self.cancel_all_sent and self.active_count != 0) {
        // Nothing is submitted after closing is observed, so one cancel-all
        // reaches every in-flight request, cancellable or not.
        if (self.ring.get_sqe()) |sqe| {
            sqe.prep_cancel(0, linux.IORING_ASYNC_CANCEL_ANY | linux.IORING_ASYNC_CANCEL_ALL);
            sqe.user_data = UserData.cancel_all;
            self.cancel_all_sent = true;
        } else |_| pending_cancels = true;
    }
    while (!closing) {
        const link = self.local_cancels.first orelse break;
        const request: *Request = @fieldParentPtr("cancel_link", link);
        if (!request.in_flight or request.cancel_sent) {
            self.local_cancels.remove(link);
            link.* = .{};
            request.local_cancel_queued = false;
            continue;
        }
        const sqe = self.ring.get_sqe() catch {
            pending_cancels = true;
            break;
        };
        self.local_cancels.remove(link);
        link.* = .{};
        request.local_cancel_queued = false;
        sqe.prep_cancel(@intFromPtr(request), 0);
        sqe.user_data = UserData.forCancel(request);
        request.cancel_sent = true;
        request.cancel_pending = true;
    }
    return pending_cancels;
}

fn flushPending(self: *Context, closing: bool) void {
    while (true) {
        const request = self.pending.pop() orelse break;
        if (closing or request.cancel_state.load(.acquire) != @backingInt(Request.CancelState.idle)) {
            self.retireCancel(request);
            request.finish(.stopped);
            continue;
        }
        const sqe = self.ring.get_sqe() catch {
            self.pending.prepend(request);
            break;
        };
        self.issue(sqe, request);
    }
}

fn processCqes(self: *Context, cqes: []const linux.io_uring_cqe) void {
    for (cqes, 0..) |cqe, index| {
        // Each CQE's request lives in a different, usually cold, operation.
        // Start fetching the next one while this completion runs.
        if (index + 1 < cqes.len) UserData.prefetchNext(cqes[index + 1].user_data);
        if (cqe.user_data == UserData.wake) {
            self.wake_armed = false;
            self.drainWake();
            continue;
        }
        if (cqe.user_data == UserData.cancel_all) continue;
        const request = UserData.requestPtr(cqe.user_data);
        request.pinned.assertUnchanged();
        // Retain address identity until both CQEs arrive. This prevents a
        // late cancellation from hitting a newly allocated operation (ABA).
        if (UserData.isCancel(cqe.user_data)) {
            request.cancel_pending = false;
            if (request.parked) self.finish(request, decodeResult(request, request.scratch.res));
            continue;
        }
        if (request.selection) |selection| {
            if (cqe.flags & linux.IORING_CQE_F_BUFFER != 0) {
                const id: u16 = @truncate(cqe.flags >> linux.IORING_CQE_BUFFER_SHIFT);
                selection.on_buffer(request.context, id, @intCast(@max(cqe.res, 0)));
            }
            // The same address remains live until the CQE without MORE,
            // even if an individual cancellation has already completed.
            if (cqe.flags & linux.IORING_CQE_F_MORE != 0) continue;
        }
        if (request.cancel_pending) {
            request.scratch = .{ .res = cqe.res };
            request.parked = true;
        } else {
            self.finish(request, decodeResult(request, cqe.res));
        }
    }
}

fn wakeLoop(ptr: *anyopaque) void {
    const self: *Context = @ptrCast(@alignCast(ptr));
    self.wake();
}

const Turn = enum { drained, idle, busy };

/// Service one batch. Only the single-ring path blocks in enter. During
/// deinit there is no enclosing run loop and we wait solely for retirement.
fn turn(self: *Context, loop: ?*RunLoop, block: bool) Turn {
    const outer = self.driving;
    self.driving = true;
    defer self.driving = outer;

    const closing = self.closing.load(.seq_cst);
    self.takeInbox();
    self.runTasks();
    const pinned = self.retirement_pins.load(.acquire) != 0;
    self.armWake(closing, pinned);
    const pending_cancels = self.flushCancels(closing);
    self.flushPending(closing);
    if (closing and self.active_count == 0 and !pinned and !self.hasQueued()) return .drained;

    const need_wake_arm = !self.wake_armed and (!closing or pinned);
    const busy = pending_cancels or need_wake_arm or (!closing and self.local_cancels.first != null) or self.hasQueued();
    // Recheck after callbacks: they can finish the loop, schedule cleanup,
    // create another context, or shut down this one.
    const wait = block and !busy and (loop == null or
        (reactors.first == reactors.last and run_loop.beginWait(loop.?, .{ .context = self, .wake = wakeLoop })));
    if (wait) {
        self.sleeping.store(true, .seq_cst);
        const ready = self.hasQueued() or closing != self.closing.load(.seq_cst);
        self.enter(if (ready) 0 else 1);
        self.sleeping.store(false, .monotonic);
        if (loop) |l| run_loop.endWait(l);
    } else if (!block or self.active_count != 0 or self.ring.sq_ready() != 0) {
        // A multi-ring poll may have woken for deferred work on the wake
        // poll itself, even when there are no application requests.
        self.enter(0);
    }
    var cqes: [256]linux.io_uring_cqe = undefined;
    const count = self.ring.copy_cqes(&cqes, 0) catch |err| switch (err) {
        error.SignalInterrupt, error.SystemResources, error.CompletionQueueOvercommitted => return .busy,
        else => std.debug.panic("zigexec: io_uring CQ failure: {s}", .{@errorName(err)}),
    };
    self.processCqes(cqes[0..count]);
    return if (count != 0 or busy) .busy else .idle;
}

fn drive(loop: *RunLoop) bool {
    if (reactors.first == reactors.last) {
        const ctx: *Context = @fieldParentPtr("link", reactors.first.?);
        return ctx.turn(loop, true) != .drained or reactors.first != reactors.last;
    }

    // Never wait for one context while another can make progress. Traverse
    // again after dispatch since callbacks can submit to earlier rings.
    var cursor = reactors.first;
    var busy = false;
    while (cursor) |link| : (cursor = link.next) {
        const ctx: *Context = @fieldParentPtr("link", link);
        if (ctx.turn(loop, false) == .busy) busy = true;
    }
    if (busy or reactors.first == reactors.last) return true;
    return waitForRings(loop);
}

fn waitForRings(loop: *RunLoop) bool {
    var cursor = reactors.first;
    defer {
        cursor = reactors.first;
        while (cursor) |link| : (cursor = link.next) {
            const ctx: *Context = @fieldParentPtr("link", link);
            ctx.sleeping.store(false, .monotonic);
        }
    }
    var target: ?*Context = null;
    poll_fds.clearRetainingCapacity();
    while (cursor) |link| : (cursor = link.next) {
        const ctx: *Context = @fieldParentPtr("link", link);
        ctx.sleeping.store(true, .seq_cst);
        const closing = ctx.closing.load(.seq_cst);
        if (ctx.hasQueued()) return true;
        if (closing and ctx.active_count == 0 and ctx.retirement_pins.load(.acquire) == 0) continue;
        const needs_cancel = if (closing)
            !ctx.cancel_all_sent and ctx.active_count != 0
        else
            ctx.local_cancels.first != null;
        if (ctx.ring.sq_ready() != 0 or needs_cancel) return true;
        target = ctx;
        poll_fds.appendAssumeCapacity(.{ .fd = ctx.ring.fd, .events = linux.POLL.IN, .revents = 0 });
        poll_fds.appendAssumeCapacity(.{ .fd = ctx.wake_fd, .events = linux.POLL.IN, .revents = 0 });
    }
    const ctx = target orelse return false;
    if (!run_loop.beginWait(loop, .{ .context = ctx, .wake = wakeLoop })) return true;
    defer run_loop.endWait(loop);
    const rc = linux.poll(poll_fds.items.ptr, @intCast(poll_fds.items.len), -1);
    switch (linux.errno(rc)) {
        .SUCCESS, .INTR => return true,
        else => @panic("zigexec: polling io_uring contexts failed"),
    }
}

fn decodeResult(request: *Request, res: i32) IoResult {
    if (request.selection != null and res == -@as(i32, @backingInt(linux.E.NOBUFS)))
        return .{ .err = error.NoBuffers };
    return decode(request.description, res);
}
