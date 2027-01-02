const std = @import("std");
const ex = @import("zigexec");
const environment = ex.protocol.environment;
const connections = ex.execution.connect;
const receivers = ex.execution.receiver;
const fluent = ex.execution.sender;
const t = std.testing;
const support = @import("support.zig");
const Event = support.Event;

const Buffer = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    fn init(allocator: std.mem.Allocator, fill: u8) !Buffer {
        const bytes = try allocator.alloc(u8, 64 * 1024);
        @memset(bytes, fill);
        return .{ .allocator = allocator, .bytes = bytes };
    }

    pub fn deinit(self: *Buffer) void {
        self.allocator.free(self.bytes);
    }
};

const BufferSource = struct {
    address: *?[*]u8,
    pub const Values = ex.Values(.{Buffer});
    pub fn Operation(comptime R: type) type {
        return struct {
            address: *?[*]u8,
            receiver: receivers.Receiver(Values, R),
            pub fn start(self: *@This()) void {
                const allocator = self.receiver.getEnv().getAllocator() catch |err| return self.receiver.setValue(err);
                const buffer = Buffer.init(allocator, 37) catch |err| return self.receiver.setValue(err);
                self.address.* = buffer.bytes.ptr;
                self.receiver.setValue(.{buffer});
            }
        };
    }
    pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
        out.* = .{ .address = self.address, .receiver = .init(receiver) };
    }
};

test "a scheduled receiver takes the original allocation from the sender environment" {
    var loop: ex.RunLoop = .{};
    var stop: ex.protocol.stop_token.StopSource = .{};
    defer stop.deinit();
    var address: ?[*]u8 = null;
    const source = fluent.asSender(BufferSource{ .address = &address });
    try t.expectError(error.MissingAllocator, source.syncWait(.{}));
    try t.expectError(error.OutOfMemory, source.syncWait(.{ .allocator = t.failing_allocator }));
    try t.expectEqual(null, address);
    var task = source.continuesOn(loop.getScheduler()).withStopToken(stop.token());
    const Capture = struct {
        buffer: ?Buffer = null,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = t.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!BufferSource.Values) void {
            self.buffer = (result catch @panic("unexpected error"))[0];
        }
        pub fn setStopped(_: *@This()) void {
            @panic("unexpected stop");
        }
    };
    var capture: Capture = .{};
    defer if (capture.buffer) |*buffer| buffer.deinit();
    var connection: connections.Connection(@TypeOf(task), *Capture) = undefined;
    connections.connectInto(&connection, &task, &capture);
    connection.start();
    try t.expect(address != null);
    try t.expectEqual(null, capture.buffer);
    loop.finish();
    loop.run();
    ex.execution.cleanup.cleanupOperation(&connection);
    const bytes = capture.buffer.?.bytes;
    try t.expectEqual(address.?, bytes.ptr);
    try t.expectEqual(64 * 1024, bytes.len);
    try t.expectEqual(37, bytes[0]);
    try t.expectEqual(37, bytes[bytes.len - 1]);
}

test "then delivers a heap buffer through a scheduler handoff" {
    const Produce = struct {
        pub fn call(_: @This(), allocator: std.mem.Allocator) !Buffer {
            return Buffer.init(allocator, 23);
        }
    };
    const task = ex.readAllocator().then(Produce, .{}).continuesOn(ex.InlineScheduler{});
    var buffer = (try task.syncWait(.{ .allocator = t.allocator })).?[0];
    defer buffer.deinit();
    try t.expectEqual(23, buffer.bytes[buffer.bytes.len - 1]);
}

// Delay completion until the source has finished all accesses to its operation.
const PausedSource = struct {
    published: *Event,
    proceed: *Event,
    exited: *std.atomic.Value(bool),
    pub const Values = ex.Values(.{i64});
    pub fn Operation(comptime R: type) type {
        return struct {
            sender: PausedSource,
            receiver: receivers.Receiver(Values, R),
            output: Values = .{42},
            pub fn start(self: *@This()) void {
                const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
                    self.receiver.setValue(err);
                    return;
                };
                thread.detach();
            }
            fn run(self: *@This()) void {
                self.sender.published.set();
                self.sender.proceed.wait();
                std.safety.assert(self.output[0] == 42);
                self.sender.exited.store(true, .release);
                self.receiver.setValue(self.output);
            }
        };
    }
    pub fn connectInto(self: PausedSource, out: anytype, receiver: anytype) void {
        out.* = .{ .sender = self, .receiver = .init(receiver) };
    }
};

test "root completion may destroy the producer after its last operation access" {
    var published: Event = .{};
    var proceed: Event = .{};
    var exited: std.atomic.Value(bool) = .init(false);
    var sender: PausedSource = .{ .published = &published, .proceed = &proceed, .exited = &exited };
    const Capture = struct {
        const Connection = connections.Connection(PausedSource, *@This());
        connection: *Connection,
        exited: *std.atomic.Value(bool),
        value: i64 = 0,
        retired: std.atomic.Value(bool) = .init(false),
        done: Event = .{},
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = t.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!PausedSource.Values) void {
            const values = result catch {
                defer self.completeOwnership();
                @panic("unexpected error");
            };
            defer self.completeOwnership();
            self.value = values[0];
        }
        pub fn setStopped(self: *@This()) void {
            defer self.completeOwnership();
            @panic("unexpected stop");
        }
        fn completeOwnership(self: *@This()) void {
            std.safety.assert(self.exited.load(.acquire));
            t.allocator.destroy(self.connection);
            self.retired.store(true, .release);
            self.done.set();
        }
    };
    const Connection = Capture.Connection;
    const connection = try t.allocator.create(Connection);
    var capture: Capture = .{ .connection = connection, .exited = &exited };
    connections.connectInto(connection, &sender, &capture);
    connection.start();
    published.wait();
    const premature = capture.retired.load(.acquire);
    proceed.set();
    capture.done.wait();
    try t.expect(!premature);
    try t.expectEqual(42, capture.value);
}

test "syncWait waits for producer completion" {
    var published: Event = .{};
    var proceed: Event = .{};
    var exited: std.atomic.Value(bool) = .init(false);
    const sender: PausedSource = .{ .published = &published, .proceed = &proceed, .exited = &exited };
    const Waiter = struct {
        sender: PausedSource,
        returned: std.atomic.Value(bool) = .init(false),
        result: i64 = 0,
        fn run(self: *@This()) void {
            const values = ex.syncWait(self.sender, .{ .allocator = t.allocator }) catch @panic("wait failed");
            std.safety.assert(self.sender.exited.load(.acquire));
            self.result = values.?[0];
            self.returned.store(true, .release);
        }
    };
    var waiter: Waiter = .{ .sender = sender };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    published.wait();
    const premature = waiter.returned.load(.acquire);
    proceed.set();
    thread.join();
    try t.expect(!premature);
    try t.expectEqual(42, waiter.result);
}

test "repeat can restart after asynchronous completion" {
    const Effect = struct {
        round: *std.atomic.Value(usize),
        pub const Values = ex.Values(.{bool});
        pub fn Operation(comptime R: type) type {
            return struct {
                round: *std.atomic.Value(usize),
                receiver: receivers.Receiver(Values, R),
                generation: usize = 0,
                output: Values = undefined,
                pub fn start(self: *@This()) void {
                    self.generation = self.round.fetchAdd(1, .monotonic) + 1;
                    const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
                        self.receiver.setValue(err);
                        return;
                    };
                    thread.detach();
                }
                fn run(self: *@This()) void {
                    const generation = self.generation;
                    self.output = .{generation == 100};
                    // All source accesses precede its terminal completion.
                    std.safety.assert(self.generation == generation);
                    std.safety.assert(self.round.load(.monotonic) == generation);
                    self.receiver.setValue(self.output);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .round = self.round, .receiver = .init(receiver) };
        }
    };
    var round: std.atomic.Value(usize) = .init(0);
    _ = try fluent.asSender(Effect{ .round = &round }).repeatUntil().syncWait(.{ .allocator = t.allocator });
    try t.expectEqual(100, round.load(.monotonic));
}

test "shared results remain owned by each subscription across scheduling and owner release" {
    const Values = ex.Values(.{u32});
    var shared = try ex.just(@as(u32, 37)).split(t.allocator);
    var loop: ex.RunLoop = .{};
    var task = shared.sender().continuesOn(loop.getScheduler());
    const Capture = struct {
        values: ?Values = null,
        pub fn getEnv(_: *@This()) environment.Env {
            return .{ .allocator = t.allocator };
        }
        pub fn setValue(self: *@This(), result: anyerror!Values) void {
            const values = result catch @panic("unexpected error");
            self.values = values;
        }
        pub fn setStopped(_: *@This()) void {
            @panic("unexpected stop");
        }
    };
    var capture: Capture = .{};
    var connection: connections.Connection(@TypeOf(task), @TypeOf(&capture)) = undefined;
    connections.connectInto(&connection, &task, &capture);
    connection.start();
    shared.deinit();
    // The shared cache is gone before the subscriber consumes its own result.
    loop.finish();
    loop.run();
    try t.expectEqual(37, capture.values.?[0]);
}
