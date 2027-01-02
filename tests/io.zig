const std = @import("std");
const ex = @import("zigexec");
const tokens = ex.protocol.stop_token;
const t = std.testing;

// Complete Linux requests inline to exercise cancellation cleanup without a ring.
pub const Backend = struct {
    pub const Instant = ex.time.Instant;
    pub const withTimeout = ex.time.withTimeout;
    pub const withDeadline = ex.time.withDeadline;
    calls: usize = 0,
    pub const Request = struct {
        description: ex.io.Description,
        context: *anyopaque,
        complete: *const fn (*anyopaque, ex.io.Result) void,
        canceled: bool = false,
    };
    pub fn cancel(_: *Backend, request: *Request) void {
        request.canceled = true;
    }
    pub fn submit(self: *Backend, request: *Request) void {
        self.calls += 1;
        if (request.canceled) return request.complete(request.context, .stopped);
        const value: usize = switch (request.description) {
            .read => |args| value: {
                @memcpy(args.buffer[0..3], "abc");
                break :value 3;
            },
            .write => |args| args.buffer.len,
            else => 0,
        };
        request.complete(request.context, .{ .value = value });
    }
};

test "Linux I/O senders remain lazy when requests complete inline" {
    var backend: Backend = .{};
    var buffer: [4]u8 = undefined;
    const sender = ex.io.readSome(&backend, 1, &buffer, 0);
    try t.expectEqual(0, backend.calls);
    try t.expectEqual(3, (try sender.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqualStrings("abc", buffer[0..3]);
    try t.expectEqual(1, backend.calls);
}

test "a file guard releases its borrow before downstream delivery in every token mode" {
    const File = ex.fs.File(*Backend);
    const Check = struct {
        fn release(file: *File, count: usize) !usize {
            try t.expectEqual(42, try file.release());
            return count;
        }
    };
    var backend: Backend = .{};
    var file: File = .{};
    var outer: tokens.StopSource = .{};
    defer outer.deinit();
    inline for (.{ .{}, .{ .stop_token = tokens.StopToken{} }, .{ .stop_token = file.control.stop.token() }, .{ .stop_token = outer.token() } }) |env| {
        file.adopt(&backend, 42);
        const work = file.view().writeSome("abc").then(Check.release, .{&file});
        try t.expectEqual(3, (try work.syncWait(env)).?[0]);
    }
    try t.expectEqual(4, backend.calls);
}

test "I/O pre-cancel unregisters callback before inline completion" {
    var backend: Backend = .{};
    var source: tokens.StopSource = .{};
    _ = source.requestStop();
    try t.expectEqual(null, try ex.io.sleepFor(&backend, 100).withStopToken(source.token()).syncWait(.{ .allocator = std.testing.allocator }));
    source.deinit();
}

test "repeat rearms the request and accepts inline completion from cancellation" {
    const CancelOnThird = struct {
        source: *tokens.StopSource,
        calls: usize = 0,
        cancels: usize = 0,
        pub const Request = Backend.Request;

        pub fn submit(self: *@This(), req: *Request) void {
            if (req.canceled or req.description.sleep != 42)
                return req.complete(req.context, .{ .err = error.StaleRequest });
            self.calls += 1;
            if (self.calls == 3) {
                _ = self.source.requestStop();
                return;
            }
            req.canceled = true; // Simulate backend-private state left by completion.
            req.complete(req.context, .{ .value = 0 });
        }
        pub fn cancel(self: *@This(), req: *Request) void {
            self.cancels += 1;
            req.complete(req.context, .stopped);
        }
        fn again() bool {
            return false;
        }
    };
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var backend = CancelOnThird{ .source = &source };
    const task = ex.io.sleepFor(&backend, 42).then(CancelOnThird.again, .{}).repeatUntil();
    try t.expectEqual(null, try task.syncWait(.{ .stop_token = source.token() }));
    try t.expectEqual(3, backend.calls);
    try t.expectEqual(1, backend.cancels);
}

test "repeat resets the transfer cursor after a short write" {
    const Fragments = struct {
        calls: usize = 0,
        pub const Request = Backend.Request;
        pub fn cancel(_: *@This(), _: *Request) void {}
        pub fn submit(self: *@This(), req: *Request) void {
            const write = req.description.write;
            if (write.offset != 8 + self.calls % 2 or write.buffer.len != 2 - self.calls % 2)
                return req.complete(req.context, .{ .err = error.StaleOffset });
            self.calls += 1;
            req.complete(req.context, .{ .value = 1 });
        }
        fn done(self: *@This(), written: usize) !bool {
            try t.expectEqual(2, written);
            return self.calls == 6;
        }
    };
    var backend: Fragments = .{};
    const task = ex.io.writeAll(&backend, 1, "ab", 8).then(Fragments.done, .{&backend}).repeatUntil();
    try t.expect((try task.syncWait(.{})) != null);
    try t.expectEqual(6, backend.calls);
}

const ShortSendBackend = struct {
    calls: usize = 0,
    total: usize = 0,
    first: ?[*]const u8 = null,
    zero: bool = false,
    fail_after: ?usize = null,
    stop: ?*tokens.StopSource = null,
    pub const Request = Backend.Request;
    pub fn cancel(_: *@This(), request: *Request) void {
        request.canceled = true;
    }
    pub fn submit(self: *@This(), request: *Request) void {
        self.calls += 1;
        if (request.canceled) return request.complete(request.context, .stopped);
        if (self.fail_after) |limit| {
            if (self.calls > limit) return request.complete(request.context, .{ .err = error.ConnectionReset });
        }
        const bytes = request.description.send.buffer;
        if (self.first) |ptr| {
            std.safety.assert(bytes.ptr == ptr + self.total);
        } else self.first = bytes.ptr;
        const count = if (self.zero) 0 else @min(bytes.len, 3);
        self.total += count;
        if (self.stop) |source| _ = source.requestStop();
        request.complete(request.context, .{ .value = count });
    }
};

test "sendAll retries short sends at the correct offset without recursive growth" {
    var backend: ShortSendBackend = .{};
    const bytes = try t.allocator.alloc(u8, 300_000);
    defer t.allocator.free(bytes);
    const task: ex.io.SendAll(*ShortSendBackend) = ex.io.sendAll(&backend, 1, bytes, 0);
    try t.expectEqual(300_000, (try task.syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(100_000, backend.calls);
    try t.expectEqual(300_000, backend.total);
}

test "sendAll handles empty buffers zero progress failure and stop between writes" {
    var backend: ShortSendBackend = .{};
    try t.expectEqual(0, (try ex.io.sendAll(&backend, 1, "", 0).syncWait(.{ .allocator = std.testing.allocator })).?[0]);
    try t.expectEqual(0, backend.calls);
    backend.zero = true;
    try t.expectError(error.WriteZero, ex.io.sendAll(&backend, 1, "abc", 0).syncWait(.{ .allocator = std.testing.allocator }));
    backend = .{ .fail_after = 1 };
    try t.expectError(error.ConnectionReset, ex.io.sendAll(&backend, 1, "abcdef", 0).syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectEqual(3, backend.total);
    var source: tokens.StopSource = .{};
    defer source.deinit();
    backend = .{ .stop = &source };
    try t.expectEqual(null, try ex.io.sendAll(&backend, 1, "abcdef", 0).withStopToken(source.token()).syncWait(.{ .allocator = std.testing.allocator }));
    try t.expectEqual(1, backend.calls);
    try t.expectEqual(3, backend.total);
}

const FragmentBackend = struct {
    pub const Request = Backend.Request;
    first_offset: u64,
    source: []const u8,
    written: [16]u8 = undefined,
    processed: usize = 0,
    calls: usize = 0,
    stop: ?*tokens.StopSource = null,

    pub fn cancel(_: *@This(), request: *Request) void {
        request.canceled = true;
    }
    pub fn submit(self: *@This(), request: *Request) void {
        self.calls += 1;
        if (request.canceled) return request.complete(request.context, .stopped);
        const expected_offset = if (self.first_offset == ex.io.current_offset) self.first_offset else self.first_offset + self.processed;
        const count = switch (request.description) {
            .write => |a| value: {
                std.safety.assert(a.offset == expected_offset);
                const n = @min(2, a.buffer.len);
                @memcpy(self.written[self.processed..][0..n], a.buffer[0..n]);
                break :value n;
            },
            .read, .recv => value: {
                const buf = switch (request.description) {
                    .read => |a| blk: {
                        std.safety.assert(a.offset == expected_offset);
                        break :blk a.buffer;
                    },
                    .recv => |a| a.buffer,
                    else => unreachable,
                };
                const n = @min(2, buf.len, self.source.len - self.processed);
                @memcpy(buf[0..n], self.source[self.processed..][0..n]);
                break :value n;
            },
            else => unreachable,
        };
        self.processed += count;
        if (self.stop) |source| _ = source.requestStop();
        request.complete(request.context, .{ .value = count });
    }
};

test "exact transfers advance explicit positions and preserve current_offset across short completions" {
    const Io = ex.io.For(*FragmentBackend);
    for ([_]u64{ 7, ex.io.current_offset }) |position| {
        var backend: FragmentBackend = .{ .first_offset = position, .source = "hello" };
        var buf: [5]u8 = undefined;
        const read: Io.ReadExact = Io.readExact(&backend, 0, &buf, position);
        try t.expectEqual(5, (try read.syncWait(.{})).?[0]);
        try t.expectEqualStrings("hello", &buf);
        backend.processed = 0;
        const write: Io.WriteAll = Io.writeAll(&backend, 0, &buf, position);
        try t.expectEqual(5, (try write.syncWait(.{})).?[0]);
        try t.expectEqualStrings("hello", backend.written[0..5]);
        try t.expectEqual(6, backend.calls);
    }
}

test "recvExact observes EOF and stop after a partial read; zero length and invalid positions do no I/O" {
    var backend: FragmentBackend = .{ .first_offset = 0, .source = "abc" };
    var buf: [4]u8 = @splat(0);
    try t.expectEqual(0, (try ex.io.recvExact(&backend, 0, buf[0..0]).syncWait(.{})).?[0]);
    try t.expectError(error.InvalidOffset, ex.io.writeAll(&backend, 0, "xy", std.math.maxInt(i64)).syncWait(.{}));
    try t.expectEqual(0, backend.calls);
    try t.expectError(error.UnexpectedEof, ex.io.recvExact(&backend, 0, &buf).syncWait(.{}));
    try t.expectEqualStrings("abc", buf[0..3]);
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    backend = .{ .first_offset = 0, .source = "1234", .stop = &stop };
    try t.expectEqual(null, try ex.io.recvExact(&backend, 0, &buf).withStopToken(stop.token()).syncWait(.{}));
    try t.expectEqual(1, backend.calls);
    try t.expectEqualStrings("12", buf[0..2]);
}

test "repeat cancels both pending I/O branches behind a single whenAll registration" {
    const Pending = struct {
        source: *tokens.StopSource,
        first: ?*Request = null,
        canceled: usize = 0,
        pub const Request = Backend.Request;

        pub fn submit(self: *@This(), request: *Request) void {
            const first = self.first orelse {
                self.first = request;
                return;
            };
            const callbacks = self.source.callbacks;
            const one_parent = callbacks.first != null and callbacks.first == callbacks.last;
            _ = self.source.requestStop();
            first.complete(first.context, if (first.canceled) .stopped else .{ .err = error.MissedFirst });
            request.complete(request.context, if (!one_parent)
                .{ .err = error.UnexpectedParentCount }
            else if (request.canceled)
                .stopped
            else
                .{ .err = error.MissedSecond });
        }

        pub fn cancel(self: *@This(), request: *Request) void {
            request.canceled = true;
            self.canceled += 1;
        }
    };
    var source: tokens.StopSource = .{};
    defer source.deinit();
    var pending = Pending{ .source = &source };
    const loop = ex.whenAll(.{ ex.io.sleepFor(&pending, 1), ex.io.sleepFor(&pending, 2) }).repeat();
    try t.expectEqual(null, try loop.syncWait(.{ .stop_token = source.token() }));
    try t.expectEqual(2, pending.canceled);
    try t.expect(source.callbacks.first == null);
}
