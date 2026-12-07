//! API examples for io-context-completion-tokens.md.
//! Historical generic-Io sketches, retained for comparison. See the concrete
//! completion interface review for the candidate now recommended for evaluation.
//!
//! These use PROPOSED standard-library interfaces and are not build targets.
//! Context, Io.withToken, UseFuture, and Callback are not current std.Io APIs.
//! sender_library denotes an external library implementing the token protocol.
//! No runtime backend or sender implementation is provided by these examples.
const std = @import("std");
const senders = @import("sender_library");
const Io = std.Io; // Proposed alias: IoWith(Direct).
const File = Io.File;
const Allocator = std.mem.Allocator;
const ReadResult = File.ReadPositionalError!usize;

// 1. Direct delivery. Run inside a context that supports direct waiting.
// A fiber context suspends this existing task; it does not spawn a read task.
pub fn directRead(io: Io, file: File, buffer: []u8) !usize {
    const buffers = [_][]u8{buffer};
    const n = try file.readPositional(io, &buffers, 0);
    try inspectBytes(buffer[0..n]);
    return n;
}

// 2. Eager operation future. The caller owns the result-consumption boundary.
// Both buffer and the scatter/gather descriptor array remain alive until join.
pub fn prefetchRead(io: Io, allocator: Allocator, file: File, buffer: []u8) !usize {
    const future_io = io.withToken(Io.UseFuture{ .allocator = allocator });
    const buffers = [_][]u8{buffer};
    var future = try file.readPositional(future_io, &buffers, 0);
    // Proposed future consumption is idempotent, as in current Io.Future.
    // This also joins the operation if independent work fails before await.
    defer _ = future.cancel(io) catch {};

    try independentWork(); // Must not access buffer while the read is pending.
    return try future.await(io);
}

// 3. Lazy sender. UseSender is supplied by a library, not mandated by std.
pub fn senderReads(io: Io, file: File, first: []u8, second: []u8) !void {
    const sender_io = io.withToken(senders.UseSender{});
    const first_buffers = [_][]u8{first};
    const second_buffers = [_][]u8{second};
    const graph = senders.whenAll(.{
        file.readPositional(sender_io, &first_buffers, 0),
        file.readPositional(sender_io, &second_buffers, 4096),
    });
    // Constructing graph has not submitted either read.
    // This illustrative library consumer starts the graph and suspends the
    // current fiber until every branch retires, including on cancellation.
    // A blocking syncWait on this event-loop thread would not be appropriate.
    const counts = try senders.awaitInTask(io, graph);
    try inspectBytes(first[0..counts[0]]);
    try inspectBytes(second[0..counts[1]]);
}

// 4. Callback delivery to a host scheduler.
// The application keeps this object, file, descriptors, and buffer alive until
// completion delivery. The host must continue driving its completion scheduler.
pub const DocumentRead = struct {
    buffer: []u8,
    buffers: [1][]u8,
    finished: bool = false,

    // Access finished only on the host scheduler in this example.
    fn onRead(raw: *anyopaque, result: ReadResult) void {
        const self: *DocumentRead = @ptrCast(@alignCast(raw));
        defer self.finished = true;
        const n = result catch |err| {
            std.debug.print("document read failed: {t}\n", .{err});
            return;
        };
        inspectBytes(self.buffer[0..n]) catch |err| {
            std.debug.print("document processing failed: {t}\n", .{err});
        };
    }
};

pub fn beginDocumentRead(
    io: Io,
    allocator: Allocator,
    host_scheduler: Io.CompletionScheduler,
    file: File,
    state: *DocumentRead,
) !void {
    state.finished = false;
    state.buffers = .{state.buffer};
    const callback_io = io.withToken(Io.Callback(ReadResult){
        .allocator = allocator,
        .context = state,
        .function = DocumentRead.onRead,
        .completion_scheduler = host_scheduler,
    });
    try file.readPositional(callback_io, &state.buffers, 0);
    // Accepted: return to the caller without waiting. Do not release state.
    // Rejected initiation: the call returns an error and no callback follows.
}

// 5. One explicit context, two root fibers, one calling OS thread.
pub fn singleThread(allocator: Allocator) !void {
    var context = try Io.Context.init(allocator, .{
        .scheduler = .single_thread_fibers,
    });
    defer context.deinit();
    errdefer {
        context.requestStop();
        context.run() catch {};
    }

    const io = context.io(); // Direct is the default completion policy.
    try context.spawn(uiTask, .{io});
    try context.spawn(backendTask, .{io});
    // No task body has executed during init/spawn.
    try context.run();
}

// 6. Two affinity domains, each using fibers internally.
// The UI context is driven on the calling thread, backend on another thread.
// A real GUI with its own loop would use host-loop integration instead.
pub fn uiAndBackend(allocator: Allocator) !void {
    var ui_context = try Io.Context.init(allocator, .{
        .scheduler = .single_thread_fibers,
    });
    defer ui_context.deinit();
    errdefer {
        ui_context.requestStop();
        ui_context.run() catch {};
    }
    var backend_context = try Io.Context.init(allocator, .{
        .scheduler = .single_thread_fibers,
    });
    defer backend_context.deinit();
    errdefer {
        backend_context.requestStop();
        backend_context.run() catch {};
    }

    try ui_context.spawn(uiTask, .{ui_context.io()});
    try backend_context.spawn(backendTask, .{backend_context.io()});
    var driver: Driver = .{ .context = &backend_context };
    {
        const thread = try std.Thread.spawn(.{}, Driver.run, .{&driver});
        defer {
            backend_context.requestStop();
            thread.join();
        }
        try ui_context.run();
    }
    if (driver.failure) |err| return err; // Read only after joining the driver.
}

const Driver = struct {
    context: *Io.Context,
    failure: ?anyerror = null,

    fn run(self: *Driver) void {
        self.context.run() catch |err| {
            self.failure = err;
        };
    }
};

// Short stand-ins for application bodies. These use the SAME Direct token,
// despite running in different execution contexts in uiAndBackend.
fn uiTask(io: Io) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(16), .awake);
}

fn backendTask(io: Io) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(5), .awake);
}

fn independentWork() !void {}

fn inspectBytes(_: []const u8) !void {}
