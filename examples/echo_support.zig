//! CLI options and benchmark instrumentation for the echo executable.
const std = @import("std");
const ex = @import("zigexec");
const net = ex.net;

pub const BufferOptions = struct {
    group: u16,
    count: u16 = 512,
    multishot: bool = true,
};

pub const Options = struct {
    port: u16 = 9000,
    ring: ex.IoUring.Options = .{},
    listen: net.ListenOptions = .{ .backlog = 512 },
    max_connections: usize = 256,
    max_sessions: ?usize = null,
    cancel_on_last: bool = false,
    provided_buffers: ?BufferOptions = null,
    credentials: ?net.TlsServer = null,
    framed: bool = false,
    queued: bool = false,
    pooled: bool = false,
    queue_capacity: usize = 64,
    stats: bool = false,
    measure_pipeline: bool = false,

    const Flag = enum {
        once,
        sessions,
        @"cancel-on-last",
        @"no-defer-taskrun",
        @"max-connections",
        @"pipeline-metrics",
        queued,
        pooled,
        @"queue-capacity",
        multishot,
        @"provided-single",
        entries,
        @"cq-entries",
        @"fixed-files",
        buffers,
        @"tcp-nodelay",
        stats,
        @"length-prefixed",
        @"tls-cert",
        @"tls-key",
        help,
    };

    pub fn parse(argv: std.process.Args) !?Options {
        var args = std.process.Args.Iterator.init(argv);
        _ = args.next();
        var options: Options = .{};
        var provided: ?bool = null;
        var buffers: u16 = 512;
        var cert: ?[:0]const u8 = null;
        var key: ?[:0]const u8 = null;
        var saw_port = false;
        var explicit_limit = false;

        while (args.next()) |arg| {
            const flag = if (std.mem.startsWith(u8, arg, "--")) std.meta.stringToEnum(Flag, arg[2..]) else null;
            switch (flag orelse {
                if (saw_port) return error.InvalidArgument;
                options.port = try std.fmt.parseInt(u16, arg, 10);
                saw_port = true;
                continue;
            }) {
                .once => options.max_sessions = 1,
                .@"cancel-on-last" => options.cancel_on_last = true,
                .@"no-defer-taskrun" => options.ring.defer_taskrun = false,
                .@"max-connections" => {
                    options.max_connections = try number(usize, &args);
                    if (options.max_connections == 0) return error.InvalidArgument;
                    explicit_limit = true;
                },
                .sessions => {
                    const count = try number(usize, &args);
                    if (count == 0) return error.InvalidArgument;
                    options.max_sessions = count;
                },
                .@"pipeline-metrics" => options.measure_pipeline = true,
                .queued => options.queued = true,
                .pooled => {
                    options.queued = true;
                    options.pooled = true;
                },
                .@"queue-capacity" => {
                    options.queue_capacity = try number(usize, &args);
                    if (options.queue_capacity == 0) return error.InvalidArgument;
                },
                .multishot => provided = true,
                .@"provided-single" => provided = false,
                .entries => options.ring.entries = try number(u16, &args),
                .@"cq-entries" => options.ring.completion_entries = try number(u32, &args),
                .@"fixed-files" => options.ring.fixed_files = try number(u16, &args),
                .buffers => buffers = try number(u16, &args),
                .@"tcp-nodelay" => options.listen.tcp_nodelay = true,
                .stats => options.stats = true,
                .@"length-prefixed" => options.framed = true,
                .@"tls-cert" => cert = args.next() orelse return error.InvalidArgument,
                .@"tls-key" => key = args.next() orelse return error.InvalidArgument,
                .help => {
                    std.debug.print("usage: zigexec-async-echo [port] [--once|--sessions N] [--cancel-on-last] [--max-connections N] [--no-defer-taskrun] [--queued|--pooled] [--queue-capacity N] [--pipeline-metrics] [--multishot|--provided-single] [--entries N] [--cq-entries N] [--fixed-files N] [--buffers N] [--stats] [--tcp-nodelay] [--length-prefixed] [--tls-cert FILE --tls-key FILE]\n", .{});
                    return null;
                },
            }
        }
        if (options.cancel_on_last and options.max_sessions == null) return error.InvalidArgument;
        if ((cert == null) != (key == null)) return error.InvalidArgument;
        if (cert) |certificate| options.credentials = .{ .certificate = certificate, .private_key = key.? };
        if (provided) |multishot| options.provided_buffers = .{ .group = 1, .count = buffers, .multishot = multishot };
        if (options.measure_pipeline and !explicit_limit) options.max_connections = @max(options.max_connections, options.max_sessions orelse 0);
        return options;
    }

    fn number(comptime T: type, args: *std.process.Args.Iterator) !T {
        return std.fmt.parseInt(T, args.next() orelse return error.InvalidArgument, 10);
    }
};

// Each owned receive releases its storage after the send. Reuse freed memory
// across reads, including when measuring allocator traffic.
pub const default_allocator = std.heap.c_allocator;

pub const Metrics = struct {
    allocations: std.atomic.Value(usize) = .init(0),
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    peak_queue: std.atomic.Value(usize) = .init(0),
    const backing = default_allocator;
    const Alignment = std.mem.Alignment;

    pub fn allocator(self: *Metrics) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    pub fn report(self: *const Metrics) void {
        std.debug.print(
            "pipeline_metrics allocations={d} peak_live_bytes={d} peak_queue_items={d}\n",
            .{ self.allocations.load(.monotonic), self.peak_bytes.load(.monotonic), self.peak_queue.load(.monotonic) },
        );
    }

    fn update(self: *Metrics, old: usize, new: usize) void {
        if (new > old) {
            const added = new - old;
            const live = self.live_bytes.fetchAdd(added, .monotonic) + added;
            _ = self.peak_bytes.fetchMax(live, .monotonic);
        } else {
            _ = self.live_bytes.fetchSub(old - new, .monotonic);
        }
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, address: usize) ?[*]u8 {
        const self: *Metrics = @ptrCast(@alignCast(ctx));
        const memory = backing.rawAlloc(len, alignment, address) orelse return null;
        _ = self.allocations.fetchAdd(1, .monotonic);
        self.update(0, len);
        return memory;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, address: usize) bool {
        const self: *Metrics = @ptrCast(@alignCast(ctx));
        if (!backing.rawResize(memory, alignment, len, address)) return false;
        self.update(memory.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, address: usize) ?[*]u8 {
        const self: *Metrics = @ptrCast(@alignCast(ctx));
        const next = backing.rawRemap(memory, alignment, len, address) orelse return null;
        self.update(memory.len, len);
        return next;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, address: usize) void {
        const self: *Metrics = @ptrCast(@alignCast(ctx));
        self.update(memory.len, 0);
        backing.rawFree(memory, alignment, address);
    }
};
