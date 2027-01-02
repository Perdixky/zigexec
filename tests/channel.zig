const std = @import("std");
const ex = @import("zigexec");
const cleanup = ex.execution.cleanup;
const traits = ex.protocol.ownership;
const tokens = ex.protocol.stop_token;
const connections = ex.execution.connect;
const fluent = ex.execution.sender;
const t = std.testing;

fn Connection(comptime S: type) type {
    return connections.Connection(S, *Terminal(S.Values));
}
fn Terminal(comptime Values: type) type {
    return struct {
        stop: tokens.StopToken = .{},
        scheduler: ex.StartScheduler = .init(ex.InlineScheduler{}),
        result: ?ex.protocol.completion.Completion(Values) = null,
        completions: usize = 0,
        pub fn getEnv(self: *@This()) ex.protocol.environment.Env {
            return .{ .stop_token = self.stop, .start_scheduler = self.scheduler };
        }
        pub fn setValue(self: *@This(), outcome: anyerror!Values) void {
            const value = outcome catch |err| {
                self.completions += 1;
                self.result = .{ .err = err };
                return;
            };
            self.completions += 1;
            self.result = .{ .value = value };
        }
        pub fn setStopped(self: *@This()) void {
            self.completions += 1;
            self.result = .stopped;
        }
    };
}

test "owned channel transfers only admitted items and drains remaining ownership" {
    const Owned = ex.net.OwnedMessage(void);
    var queue = try ex.sync.Channel(Owned).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();

    var a = try Owned.init(t.allocator, .{ .payload = "A" });
    defer a.deinit();
    var b = try Owned.init(t.allocator, .{ .payload = "B" });
    defer b.deinit();
    _ = try queue.sendOwned(&a).syncWait(.{});
    try t.expect(!a.isOwned());
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var pending = queue.sendOwned(&b);
    var result: Terminal(@TypeOf(pending).Values) = .{ .stop = stop.token() };
    var operation: Connection(@TypeOf(pending)) = undefined;
    connections.connectInto(&operation, &pending, &result);
    operation.start();
    try t.expectEqual(0, result.completions);
    _ = stop.requestStop();
    try t.expect(result.result.? == .stopped);
    try t.expectEqual(1, result.completions);
    try t.expectEqualStrings("B", b.frame.payload);

    var first = (try queue.receive().syncWait(.{})).?[0].?;
    defer first.deinit();
    try t.expectEqualStrings("A", first.frame.payload);
    _ = try queue.sendOwned(&b).syncWait(.{});
    try t.expect(!b.isOwned());
}

test "sync.channel drains owned items after child cleanup on every completion path" {
    const Owned = ex.net.OwnedMessage(void);
    const Queue = ex.sync.Channel(Owned);
    const Outcome = enum { value, err, stopped, factory_error };
    const Work = struct {
        queue: *Queue,
        cleaned: *usize,
        outcome: Outcome,
        pub const Values = ex.Values(.{usize});
        const Spec = @This();

        pub fn connectInto(self: Spec, out: anytype, receiver: anytype) void {
            out.* = .{ .work = self, .receiver = receiver };
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                work: Spec,
                receiver: R,
                pub fn start(self: *@This()) void {
                    switch (self.work.outcome) {
                        .value => self.receiver.setValue(Values{42}),
                        .err => self.receiver.setValue(error.WorkFailed),
                        .stopped => self.receiver.setStopped(),
                        .factory_error => unreachable,
                    }
                }
                pub fn deinit(self: *@This()) void {
                    std.safety.assert(self.work.queue.count == 1);
                    self.work.cleaned.* += 1;
                }
            };
        }
    };
    const Handler = struct {
        cleaned: *usize,
        outcome: Outcome,
        storage: Queue = undefined,
        pub fn call(self: *@This(), input: Queue) !cleanup.OnDeinit(Queue.deinit).LetValue(fluent.Sender(Work), .{}) {
            self.storage = input;
            const queue = &self.storage;
            errdefer queue.deinit();
            var item = try Owned.init(t.allocator, .{ .payload = "queued" });
            defer item.deinit();
            _ = try queue.sendOwned(&item).syncWait(.{});
            if (self.outcome == .factory_error) return error.FactoryFailed;
            const work = fluent.asSender(Work{ .queue = queue, .cleaned = self.cleaned, .outcome = self.outcome });
            return cleanup.onDeinit(queue, Queue.deinit).letValue(work, .{});
        }
    };

    var allocator = std.testing.FailingAllocator.init(t.allocator, .{});
    var cleaned: usize = 0;
    var scope = ex.sync.channel(Owned, .{ .capacity = 1, .allocator = allocator.allocator() })
        .letValue(Handler, .{ .cleaned = &cleaned, .outcome = .value })
        .retire();
    var result: Terminal(@TypeOf(scope).Values) = .{};
    var operation: Connection(@TypeOf(scope)) = undefined;
    connections.connectInto(&operation, &scope, &result);
    try t.expectEqual(0, allocator.allocations);
    operation.start();
    try t.expectEqual(1, result.completions);
    try t.expectEqual(42, result.result.?.value[0]);
    try t.expectEqual(1, cleaned);
    try t.expectEqual(1, allocator.deallocations);

    try t.expectError(error.WorkFailed, ex.sync.channel(Owned, .{ .capacity = 1, .allocator = allocator.allocator() })
        .letValue(Handler, .{ .cleaned = &cleaned, .outcome = .err })
        .syncWait(.{}));
    try t.expectEqual(null, try ex.sync.channel(Owned, .{ .capacity = 1, .allocator = allocator.allocator() })
        .letValue(Handler, .{ .cleaned = &cleaned, .outcome = .stopped })
        .syncWait(.{}));
    try t.expectError(error.FactoryFailed, ex.sync.channel(Owned, .{ .capacity = 1, .allocator = allocator.allocator() })
        .letValue(Handler, .{ .cleaned = &cleaned, .outcome = .factory_error })
        .syncWait(.{}));
    try t.expectEqual(3, cleaned);
    try t.expectEqual(4, allocator.deallocations);
}

test "P0260 try operations distinguish contention, capacity, and closure without allocating" {
    var alloc = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    var q = try ex.sync.Channel(u32).init(alloc.allocator(), 3);
    defer q.deinit();
    try t.expectEqual(3, q.capacity());
    try t.expectEqual(alloc.allocator().ptr, q.getAllocator().ptr);
    try t.expect(!q.isClosed());
    try t.expectError(error.ChannelEmpty, q.tryPop());
    {
        q.mutex.lock();
        defer q.mutex.unlock();
        try t.expectError(error.ChannelBusy, q.tryPop());
        try t.expectError(error.ChannelBusy, q.tryPush(4));
    }
    for (0..3) |i| try q.tryPush(@intCast(i));
    for (0..32) |i| {
        try t.expectError(error.ChannelFull, q.tryPush(100));
        try t.expectEqual(i, try q.tryPop());
        try q.tryPush(@intCast(i + 3));
    }
    q.close();
    q.close();
    try t.expect(q.isClosed());
    try t.expectError(error.ChannelClosed, q.tryPush(100));
    try t.expectEqual(32, try q.tryPop());
    try t.expectEqual(33, (try q.asyncPop().syncWait(.{})).?[0]);
    try t.expectEqual(34, (try q.receive().syncWait(.{})).?[0].?);
    try t.expectError(error.ChannelClosed, q.tryPop());
    try t.expectError(error.ChannelClosed, q.asyncPop().syncWait(.{}));
    try t.expectError(error.ChannelClosed, q.asyncPush(100).syncWait(.{}));
    try t.expectEqual(1, alloc.allocations);
}

test "try operations never run a pending continuation or steal a reserved slot" {
    const Q = ex.sync.Channel(u32);
    var q = try Q.init(t.allocator, 1);
    defer q.deinit();
    var read: Terminal(Q.AsyncPop.Values) = .{};
    var pop: Connection(Q.AsyncPop) = undefined;
    var pop_sender = q.asyncPop();
    connections.connectInto(&pop, &pop_sender, &read);
    pop.start();
    try t.expectError(error.ChannelBusyAsync, q.tryPush(1));
    try t.expectEqual(0, read.completions);
    _ = try q.asyncPush(2).syncWait(.{});
    try t.expectEqual(1, read.completions);
    try t.expectEqual(2, read.result.?.value[0]);
    try q.tryPush(3);
    var written: Terminal(Q.AsyncPush.Values) = .{};
    var push: Connection(Q.AsyncPush) = undefined;
    var push_sender = q.asyncPush(4);
    connections.connectInto(&push, &push_sender, &written);
    push.start();
    try t.expectError(error.ChannelBusyAsync, q.tryPop());
    try t.expectEqual(0, written.completions);
    try t.expectEqual(3, (try q.asyncPop().syncWait(.{})).?[0]);
    try t.expectEqual(1, written.completions);
    try t.expect(written.result.? == .value);
    try t.expectEqual(4, try q.tryPop());
}

test "asyncPop hands a committed item back on the receiver scheduler even after late stop" {
    const Q = ex.sync.Channel(u32);
    var q = try Q.init(t.allocator, 1);
    defer q.deinit();
    var loop: ex.RunLoop = .{};
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    var read: Terminal(Q.AsyncPop.Values) = .{ .stop = stop.token(), .scheduler = .init(loop.getScheduler()) };
    var op: Connection(Q.AsyncPop) = undefined;
    var sender = q.asyncPop();
    connections.connectInto(&op, &sender, &read);
    op.start();
    _ = try q.send(42).syncWait(.{});
    _ = stop.requestStop();
    try t.expectEqual(0, read.completions);
    loop.finish();
    loop.run();
    try t.expectEqual(1, read.completions);
    try t.expectEqual(42, read.result.?.value[0]);
    try t.expectError(error.ChannelEmpty, q.tryPop());
}

test "async close and cancellation return through the scheduler and leave inputs untouched" {
    const Owned = ex.net.OwnedMessage(void);
    const Q = ex.sync.Channel(Owned);
    for ([_]bool{ false, true }) |cancel| {
        var q = try Q.init(t.allocator, 1);
        defer q.deinit();
        var first = try Owned.init(t.allocator, .{ .payload = "first" });
        defer first.deinit();
        var second = try Owned.init(t.allocator, .{ .payload = "second" });
        defer second.deinit();
        try q.tryPush(&first);
        try t.expect(!first.isOwned());
        try t.expectError(error.ChannelFull, q.tryPush(&second));
        var stop: tokens.StopSource = .{};
        defer stop.deinit();
        var loop: ex.RunLoop = .{};
        var result: Terminal(Q.AsyncPush.Values) = .{ .stop = stop.token(), .scheduler = .init(loop.getScheduler()) };
        var op: Connection(Q.AsyncPush) = undefined;
        var sender = q.asyncPush(&second);
        connections.connectInto(&op, &sender, &result);
        op.start();
        if (cancel) _ = stop.requestStop() else q.close();
        try t.expectEqual(0, result.completions);
        loop.finish();
        loop.run();
        try t.expectEqual(1, result.completions);
        if (cancel) try t.expect(result.result.? == .stopped) else try t.expectEqual(error.ChannelClosed, result.result.?.err);
        q.close();
        try t.expectError(error.ChannelClosed, q.tryPush(&second));
        try t.expectEqualStrings("second", second.frame.payload);
        // The first, unclaimed item is owned by q and released in deinit.
    }
}

test "scoped queue exposes the same strict operations and preserves optional payloads" {
    const Q = ex.sync.Channel(?u32);
    const Work = struct {
        queue: Q = undefined,
        const Body = Q.AsyncPush.LetValue(Q.AsyncPop, .{});
        pub fn call(self: *@This(), input: Q) !cleanup.OnDeinit(Q.deinit).LetValue(Body, .{}) {
            self.queue = input;
            const q = &self.queue;
            errdefer q.deinit();
            try t.expect(!q.isClosed());
            try t.expectEqual(2, q.capacity());
            try t.expectEqual(t.allocator.ptr, q.getAllocator().ptr);
            try q.tryPush(12);
            try t.expectEqual(12, (try q.tryPop()).?);
            return cleanup.onDeinit(q, Q.deinit).letValue(q.asyncPush(null).letValue(q.asyncPop(), .{}), .{});
        }
    };
    const result = try ex.sync.channel(?u32, .{ .capacity = 2 }).letValue(Work, .{}).syncWait(.{ .allocator = t.allocator });
    try t.expect(result.?[0] == null);
}

test "direct handoff preserves FIFO across strict and end-of-stream receivers" {
    const Q = ex.sync.Channel(?*u32);
    var q = try Q.init(t.allocator, 1);
    defer q.deinit();

    var legacy_result: Terminal(Q.Receive.Values) = .{};
    var strict_result: Terminal(Q.AsyncPop.Values) = .{};
    var legacy: Connection(Q.Receive) = undefined;
    var strict: Connection(Q.AsyncPop) = undefined;
    var legacy_sender = q.receive();
    connections.connectInto(&legacy, &legacy_sender, &legacy_result);
    var strict_sender = q.asyncPop();
    connections.connectInto(&strict, &strict_sender, &strict_result);
    legacy.start();
    strict.start();

    _ = try q.send(null).syncWait(.{});
    try t.expectEqual(1, legacy_result.completions);
    try t.expectEqual(@as(??*u32, @as(?*u32, null)), legacy_result.result.?.value[0]);
    try t.expectEqual(0, strict_result.completions);

    var payload: u32 = 42;
    _ = try q.send(&payload).syncWait(.{});
    try t.expectEqual(1, strict_result.completions);
    try t.expectEqual(&payload, strict_result.result.?.value[0].?);

    try q.tryPush(&payload);
    q.drain();
    try t.expectError(error.ChannelClosed, q.tryPop());
    try t.expectEqual(@as(??*u32, null), (try q.receive().syncWait(.{})).?[0]);
}

test "asyncPop releases an owned value when the return scheduler rejects delivery" {
    const Owned = ex.net.OwnedMessage(void);
    var q = try ex.sync.Channel(Owned).init(t.allocator, 1);
    defer q.deinit();
    var item = try Owned.init(t.allocator, .{ .payload = "unique" });
    defer item.deinit();
    _ = try q.asyncPush(&item).syncWait(.{});
    try t.expect(!item.isOwned());
    var loop: ex.RunLoop = .{};
    loop.finish();
    try t.expectError(error.SchedulerStopped, q.asyncPop().syncWait(.{ .start_scheduler = ex.StartScheduler.init(loop.getScheduler()) }));
    try t.expectError(error.ChannelEmpty, q.tryPop());
}

test "a pre-cancelled asynchronous operation preserves the queue" {
    var q = try ex.sync.Channel(u8).init(t.allocator, 2);
    defer q.deinit();
    var stop: tokens.StopSource = .{};
    defer stop.deinit();
    _ = stop.requestStop();
    const env = .{ .stop_token = stop.token() };
    try q.tryPush(8);
    try t.expectEqual(null, try q.asyncPop().syncWait(env));
    try t.expectEqual(null, try q.asyncPush(9).syncWait(env));
    try t.expectEqual(8, try q.tryPop());
    try t.expectError(error.ChannelEmpty, q.tryPop());
}

test "concurrent producers with try and async fallback retain per-producer FIFO" {
    const producers = 3;
    const items = 256;
    const Entry = struct { producer: usize, index: usize };
    const Q = ex.sync.Channel(Entry);
    const Writer = struct {
        fn run(q: *Q, id: usize) void {
            for (0..items) |i| {
                const item = Entry{ .producer = id, .index = i };
                q.tryPush(item) catch |err| switch (err) {
                    error.ChannelClosed => return,
                    else => _ = q.asyncPush(item).syncWait(.{}) catch |failure| switch (failure) {
                        error.ChannelClosed => return,
                        else => unreachable,
                    },
                };
            }
        }
    };
    var q = try Q.init(t.allocator, 5);
    defer q.deinit();
    var threads: [producers]std.Thread = undefined;
    var started: usize = 0;
    defer {
        q.close();
        for (threads[0..started]) |thread| thread.join();
    }
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, Writer.run, .{ &q, i });
        started += 1;
    }
    var expected: [producers]usize = @splat(0);
    for (0..items * producers) |_| {
        const item = q.tryPop() catch (try q.asyncPop().syncWait(.{})).?[0];
        try t.expectEqual(expected[item.producer], item.index);
        expected[item.producer] += 1;
    }
    for (expected) |n| try t.expectEqual(items, n);
    try t.expectError(error.ChannelEmpty, q.tryPop());
}

test "channel endpoints share the FIFO, close state and backpressure" {
    const Q = ex.sync.Channel(u32);
    var q = try Q.init(t.allocator, 1);
    defer q.deinit();
    const producer: Q.Producer = q.producer();
    const consumer: Q.Consumer = q.consumer();
    try t.expect(!@hasDecl(Q.Producer, "receive") and !@hasDecl(Q.Producer, "tryPop") and !@hasDecl(Q.Producer, "asyncPop"));
    try t.expect(!@hasDecl(Q.Consumer, "send") and !@hasDecl(Q.Consumer, "tryPush") and !@hasDecl(Q.Consumer, "asyncPush"));
    try t.expectEqual(@sizeOf(*Q), @sizeOf(Q.Producer));
    try t.expectEqual(@sizeOf(*Q), @sizeOf(Q.Consumer));
    try t.expectEqual(1, producer.capacity());
    try t.expectEqual(producer.capacity(), consumer.capacity());
    try producer.tryPush(10);
    try t.expectError(error.ChannelFull, producer.tryPush(20));
    const pair = ex.whenAll(.{ producer.asyncPush(20), consumer.asyncPop() });
    try t.expectEqual(10, (try pair.syncWait(.{})).?[0]);
    try t.expectEqual(20, try consumer.tryPop());
    _ = (try producer.send(30).syncWait(.{})).?;
    consumer.close();
    try t.expect(producer.isClosed());
    try t.expectError(error.ChannelClosed, producer.tryPush(40));
    try t.expectEqual(30, (try consumer.receive().syncWait(.{})).?[0].?);
    try t.expectError(error.ChannelClosed, consumer.asyncPop().syncWait(.{}));
    producer.close();
    try t.expect(consumer.isClosed());
}

test "scoped channel endpoints transfer owned messages without extending the loan" {
    const Owned = ex.net.OwnedMessage(void);
    const Q = ex.sync.Channel(Owned);
    const Work = struct {
        item: *Owned,
        queue: Q = undefined,
        const Body = ex.Sequence(.{ Q.Producer.SendOwned, Q.Consumer.Receive });
        pub fn call(self: *@This(), queue: Q) cleanup.OnDeinit(Q.deinit).LetValue(Body, .{}) {
            self.queue = queue;
            const body = ex.sequence(.{ self.queue.producer().sendOwned(self.item), self.queue.consumer().receive() });
            return cleanup.onDeinit(&self.queue, Q.deinit).letValue(body, .{});
        }
    };
    try t.expect(!traits.isTransferable(Q.Producer));
    try t.expect(!traits.isTransferable(Q.Consumer));
    var item = try Owned.init(t.allocator, .{ .payload = "hello" });
    defer item.deinit();
    const work = ex.sync.channel(Owned, .{ .capacity = 1 }).letValue(Work, .{ .item = &item });
    var result = (try work.syncWait(.{ .allocator = t.allocator })).?[0].?;
    defer result.deinit();
    try t.expect(!item.isOwned());
    try t.expectEqualStrings("hello", result.frame.payload);
}
