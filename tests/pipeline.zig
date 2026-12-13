const std = @import("std");
const ex = @import("zigexec");
const t = std.testing;

fn Connection(comptime S: type) type {
    return ex.Connection(S, *Terminal(S.Values));
}
fn Terminal(comptime Values: type) type {
    return struct {
        stop: ex.StopToken = .{},
        result: ?ex.Completion(Values) = null,
        completions: usize = 0,
        pub fn getEnv(self: *@This()) ex.Env {
            return .{ .stop_token = self.stop };
        }
        pub fn setValue(self: *@This(), value: *const Values) void {
            self.completions += 1;
            self.result = .{ .value = value.* };
        }
        pub fn setError(self: *@This(), err: anyerror) void {
            self.completions += 1;
            self.result = .{ .err = err };
        }
        pub fn setStopped(self: *@This()) void {
            self.completions += 1;
            self.result = .stopped;
        }
    };
}

const Decode = struct {
    pub fn State(comptime Input: type) type {
        return struct {
            input: Input = "",
            ended: bool = false,
            pub const Output = u8;
            pub fn accept(self: *@This(), input: Input) void {
                self.input = input;
            }
            pub fn step(self: *@This()) !ex.pipe.Step(u8) {
                if (self.input.len == 0) return if (self.ended) .done else .need_input;
                const byte = self.input[0];
                self.input = self.input[1..];
                if (byte == '!') return error.InvalidFrame;
                return .{ .output = byte };
            }
            pub fn endInput(self: *@This()) void {
                self.ended = true;
            }
        };
    }
    pub fn init(_: @This(), comptime T: type) State(T) {
        return .{};
    }
};

const IOPipeSource = struct {
    reads: *usize,
    next: usize = 0,
    pub const Item = []const u8;
    pub fn feed(self: @This(), consumer: anytype) ex.source.FromPull(@This()).Feed(@TypeOf(consumer)) {
        return ex.source.fromPull(self).feed(consumer);
    }
    pub fn pull(self: *@This()) ex.Just(.{?Item}) {
        const items = [_]Item{ "abc", "de" };
        self.reads.* += 1;
        if (self.next == items.len) return ex.just(.{@as(?Item, null)});
        defer self.next += 1;
        return ex.just(.{@as(?Item, items[self.next])});
    }
};

const GateSink = struct {
    gate: *ex.sync.Semaphore,
    seen: *std.ArrayList(u8),
    finalizations: *usize,
    stop_at: u8,
    wrote: usize = 0,

    const Append = struct {
        item: u8,
        sink: *GateSink,
        pub fn call(self: @This()) !void {
            try self.sink.seen.append(t.allocator, self.item);
            self.sink.wrote += 1;
        }
    };
    pub fn push(self: *@This(), item: u8) ex.sync.Semaphore.Acquire.Then(Append, .{}) {
        if (item != self.stop_at) self.gate.release() catch unreachable;
        return self.gate.acquire().then(Append, .{ item, self });
    }
    pub fn finish(self: *@This()) ex.Just(.{usize}) {
        self.finalizations.* += 1;
        return ex.just(.{self.wrote});
    }
};

test "third-party decoder resumes at the next output and starts with independent state" {
    var cursor = (Decode{}).init([]const u8);
    cursor.accept("12");
    try t.expectEqual(@as(u8, '1'), (try cursor.step()).output);
    try t.expectEqual(@as(u8, '2'), (try cursor.step()).output);
    try t.expect((try cursor.step()) == .need_input);
    cursor.endInput();
    try t.expect((try cursor.step()) == .done);

    var reads: usize = 0;
    var finalizations: usize = 0;
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(t.allocator);
    var gate = try ex.sync.Semaphore.init(0, 1);
    const pipeline = ex.sender(IOPipeSource{ .reads = &reads }, Decode{}, GateSink{
        .gate = &gate,
        .seen = &seen,
        .stop_at = 'b',
        .finalizations = &finalizations,
    });
    var result: Terminal(@TypeOf(pipeline).Values) = .{};
    var operation: Connection(@TypeOf(pipeline)) = undefined;
    ex.connectInto(&operation, pipeline, &result);
    try t.expectEqual(0, reads);
    operation.start();
    try t.expectEqualStrings("a", seen.items);
    try t.expectEqual(1, reads);
    try t.expectEqual(0, result.completions);
    try gate.release();
    try t.expectEqualStrings("abcde", seen.items);
    try t.expectEqual(5, result.result.?.value[0]);
    try t.expectEqual(1, result.completions);
    try t.expectEqual(1, finalizations);

    seen.clearRetainingCapacity();
    result = .{};
    ex.connectInto(&operation, pipeline, &result);
    operation.start();
    try gate.release();
    try t.expectEqualStrings("abcde", seen.items);
    try t.expectEqual(5, result.result.?.value[0]);
    try t.expectEqual(2, finalizations);
}

test "canceling a blocked delivery skips tail processing and sink finish" {
    var reads: usize = 0;
    var finalizations: usize = 0;
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(t.allocator);
    var gate = try ex.sync.Semaphore.init(0, 1);
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    const pipeline = ex.sender(IOPipeSource{ .reads = &reads }, Decode{}, GateSink{
        .gate = &gate,
        .seen = &seen,
        .stop_at = 'b',
        .finalizations = &finalizations,
    });
    var result: Terminal(@TypeOf(pipeline).Values) = .{ .stop = stop.token() };
    var operation: Connection(@TypeOf(pipeline)) = undefined;
    ex.connectInto(&operation, pipeline, &result);
    operation.start();
    _ = stop.requestStop();
    try t.expectEqual(1, result.completions);
    try t.expect(result.result.? == .stopped);
    try t.expectEqualStrings("a", seen.items);
    try t.expectEqual(1, reads);
    try t.expectEqual(0, finalizations);
}

test "fluent pipes infer intermediate types and leave a reusable prefix" {
    const Text = struct {
        fn length(bytes: []const u8) !usize {
            if (bytes.len == 0) return error.EmptyItem;
            return bytes.len;
        }
        fn atLeast(min: usize, len: usize) bool {
            return len >= min;
        }
    };
    const input = ex.source.fromSlice([]const u8, &.{ "a", "bb", "ccc", "dddd", "" });
    const lengths = ex.pipe.map(Text.length, .{}).filter(Text.atLeast, .{2});
    const batches: ex.pipe.Map(Text.length, .{}).Filter(Text.atLeast, .{usize}).Take.Chunk(2) = lengths.take(3).chunk(2);

    // The limited branch flushes [2, 3] and [4] without reading the empty string.
    try t.expectEqual(2, (try ex.pipeline(input, batches, ex.sink.count()).syncWait(.{})).?[0]);
    try t.expectError(error.EmptyItem, ex.pipeline(input, lengths, ex.sink.count()).syncWait(.{}));
    try t.expect(!@hasDecl(ex.pipe, "chain"));
    try t.expect(!@hasDecl(ex.pipe, "Chain"));
}

test "then and through accept a function or a struct type with the same captures" {
    const time = struct {
        fn time(y: u32, x: u32) u32 {
            return x * y;
        }
    }.time;
    const Time = struct {
        y: u32,
        pub fn call(self: @This(), x: u32) u32 {
            return x * self.y;
        }
    };

    const input = ex.just(@as(u32, 3));
    inline for (.{ time, Time }) |callback| {
        const work = input.then(callback, .{2});
        try t.expectEqual(@as(u32, 6), (try work.syncWait(.{})).?[0]);
        const transform = ex.pipe.through(callback, .{2});
        var cursor = transform.init(u32);
        cursor.accept(3);
        try t.expectEqual(@as(u32, 6), cursor.step().output);

        var batches = ex.pipe.take(5).through(callback, .{2}).chunk(3).init(u32);
        for (1..6) |i| {
            try batches.accept(@intCast(i));
            const step = try batches.step();
            switch (i) {
                3 => try t.expectEqualSlices(u32, &.{ 2, 4, 6 }, step.output.slice()),
                5 => try t.expectEqualSlices(u32, &.{ 8, 10 }, step.output.slice()),
                else => try t.expect(step == .need_input),
            }
        }
        try t.expect((try batches.step()) == .done);
    }

    const twice: ex.pipe.Through(time, .{u32}).Through(Time, .{}) =
        ex.pipe.through(time, .{2}).through(Time, .{2});
    var cursor = twice.init(u32);
    try cursor.accept(3);
    try t.expectEqual(@as(u32, 12), (try cursor.step()).output);
}

test "through binds captures before each item and propagates callback errors" {
    const Ops = struct {
        fn length(bytes: []const u8) usize {
            return bytes.len;
        }
        fn remaining(limit: usize, len: usize) !usize {
            if (len > limit) return error.TooLong;
            return limit - len;
        }
        fn add(total: *usize, n: usize) void {
            total.* += n;
        }
    };
    const input = ex.source.fromSlice([]const u8, &.{ "a", "abc", "abcde" });
    const limit: usize = 4;
    const remaining: ex.pipe.Through(Ops.length, .{}).Through(Ops.remaining, .{usize}) =
        ex.pipe.through(Ops.length, .{}).through(Ops.remaining, .{limit});
    var total: usize = 0;
    _ = try ex.pipeline(input, remaining.take(2), ex.sink.push(Ops.add, .{&total})).syncWait(.{});
    try t.expectEqual(4, total);
    try t.expectError(error.TooLong, ex.pipeline(input, remaining, ex.sink.discard()).syncWait(.{}));
}

test "take limits the inputs or outputs of a custom pipe in call order" {
    const input = ex.source.fromSlice([]const u8, &.{ "abc", "!" });
    const one_byte = ex.pipe.through(Decode, .{}).take(1);
    const one_frame = ex.pipe.take(1).through(Decode, .{});
    try t.expectEqual(1, (try ex.pipeline(input, one_byte, ex.sink.count()).syncWait(.{})).?[0]);
    try t.expectEqual(3, (try ex.pipeline(input, one_frame, ex.sink.count()).syncWait(.{})).?[0]);
}

test "batch tails, early completion, empty input, errors, and long synchronous drives" {
    const Record = struct {
        sums: *std.ArrayList(usize),
        pub fn call(self: @This(), batch: anytype) ex.Just(.{usize}).Then(Append, .{}) {
            var sum: usize = 0;
            for (batch.slice()) |n| sum += n;
            return ex.just(sum).then(Append, .{self.sums});
        }
        const Append = struct {
            sums: *std.ArrayList(usize),
            pub fn call(self: @This(), sum: usize) !void {
                try self.sums.append(t.allocator, sum);
            }
        };
    };
    var sums: std.ArrayList(usize) = .empty;
    defer sums.deinit(t.allocator);
    const input = ex.source.fromSlice(usize, &.{ 1, 2, 3, 4, 5, 6 });
    const sink = ex.sink.push(Record, .{&sums});
    const first_five = ex.pipe.take(5).chunk(3);
    _ = try ex.pipeline(input, first_five, sink).syncWait(.{});
    try t.expectEqualSlices(usize, &.{ 6, 9 }, sums.items);
    sums.clearRetainingCapacity();
    _ = try ex.pipeline(input, ex.pipe.chunk(3).take(1), sink).syncWait(.{});
    try t.expectEqualSlices(usize, &.{6}, sums.items);
    try t.expectEqual(0, (try ex.sender(ex.source.fromSlice(u8, ""), ex.pipe.chunk(2), ex.sink.count()).syncWait(.{})).?[0]);
    try t.expectEqual(0, (try ex.sender(input, ex.pipe.take(0), ex.sink.count()).syncWait(.{})).?[0]);
    try t.expectError(error.InvalidFrame, ex.sender(ex.source.fromSlice([]const u8, &.{"a!b"}), Decode{}, ex.sink.discard()).syncWait(.{}));
    const Filter = struct {
        fn keep(n: usize) bool {
            return n % 2 == 0;
        }
    };
    try t.expectEqual(3, (try ex.sender(input, ex.pipe.filter(Filter.keep, .{}), ex.sink.count()).syncWait(.{})).?[0]);
    const many: [100_000]u8 = @splat(1);
    try t.expectEqual(many.len, (try ex.sender(ex.source.fromSlice(u8, &many), ex.pipe.identity(), ex.sink.count()).syncWait(.{})).?[0]);
}

test "a capacity-one channel overlaps two pipeline branches and preserves byte order" {
    const Read = struct {
        reads: *usize,
        next: usize = 0,
        pub fn pull(self: *@This()) ex.Just(.{?u8}) {
            const input = "ABC";
            self.reads.* += 1;
            if (self.next == input.len) return ex.just(.{@as(?u8, null)});
            defer self.next += 1;
            return ex.just(.{@as(?u8, input[self.next])});
        }
    };
    var queue = try ex.sync.Channel(u8).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();
    var gate = try ex.sync.Semaphore.init(0, 1);
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(t.allocator);
    var reads: usize = 0;
    var finalizations: usize = 0;
    const read = ex.sender(Read{ .reads = &reads }, ex.pipe.identity(), queue.writer());
    const write = ex.sender(queue.reader(), ex.pipe.identity(), GateSink{
        .gate = &gate,
        .seen = &seen,
        .stop_at = 'A',
        .finalizations = &finalizations,
    });
    const pair = ex.whenAll(.{ read, write });
    var result: Terminal(@TypeOf(pair).Values) = .{};
    var operation: Connection(@TypeOf(pair)) = undefined;
    ex.connectInto(&operation, pair, &result);
    operation.start();
    try t.expectEqualStrings("", seen.items);
    // A is with the writer, B occupies the only slot, and C waits to enter.
    try t.expectEqual(3, reads);
    try t.expectEqual(1, queue.count);
    try t.expectEqual(0, result.completions);
    try gate.release();
    try t.expectEqualStrings("ABC", seen.items);
    try t.expectEqual(4, reads);
    try t.expectEqual(1, result.completions);
    try t.expectEqual(3, result.result.?.value[0]);
    try t.expectEqual(1, finalizations);
}

test "an early successful consumer cancels a pending producer and preserves its own result" {
    var input = try ex.sync.Channel(u8).init(t.allocator, 1);
    defer input.deinit();
    var queue = try ex.sync.Channel(u8).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();
    _ = try input.send('A').syncWait(.{});
    const read = ex.sender(input.reader(), ex.pipe.identity(), queue.writer());
    const write = ex.sender(queue.reader(), ex.pipe.take(1), ex.sink.count());
    const pair = ex.finishWith(read, write);
    try t.expectEqual(1, (try pair.syncWait(.{})).?[0]);
    try t.expect(input.receiving.isEmpty());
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
    _ = try queue.writer().push(&a).syncWait(.{});
    try t.expect(!a.isOwned());
    var stop: ex.StopSource = .{};
    defer stop.deinit();
    const pending = queue.writer().push(&b);
    var result: Terminal(@TypeOf(pending).Values) = .{ .stop = stop.token() };
    var operation: Connection(@TypeOf(pending)) = undefined;
    ex.connectInto(&operation, pending, &result);
    operation.start();
    try t.expectEqual(0, result.completions);
    _ = stop.requestStop();
    try t.expect(result.result.? == .stopped);
    try t.expectEqual(1, result.completions);
    try t.expectEqualStrings("B", b.frame.payload);

    var first = (try queue.receive().syncWait(.{})).?[0].?;
    defer first.deinit();
    try t.expectEqualStrings("A", first.frame.payload);
    _ = try queue.writer().push(&b).syncWait(.{});
    try t.expect(!b.isOwned());
}

test "a downstream failure cancels a pending upstream" {
    var input = try ex.sync.Channel(u8).init(t.allocator, 1);
    defer input.deinit();
    var queue = try ex.sync.Channel(u8).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();
    const Failure = struct {
        pub fn call(_: @This(), _: u8) ex.JustError(.{}) {
            return ex.justError(ex.Values(.{}), error.WriteFailed);
        }
    };
    _ = try input.send('a').syncWait(.{});
    const read = ex.sender(input.reader(), ex.pipe.identity(), queue.writer());
    const write = ex.sender(queue.reader(), ex.pipe.identity(), ex.sink.push(Failure, .{}));
    try t.expectError(error.WriteFailed, ex.whenAll(.{ read, write }).syncWait(.{}));
    try t.expect(input.receiving.isEmpty());
}

test "pull cleans up an item's release sender before retrying or publishing its terminal result" {
    const Release = struct {
        cleaned: *usize,
        fail: bool,
        pub const Values = ex.Values(.{});
        const Spec = @This();

        pub fn connectInto(self: Spec, out: anytype, receiver: anytype) void {
            out.* = .{ .release = self, .receiver = receiver };
        }
        pub fn Operation(comptime R: type) type {
            return struct {
                release: Spec,
                receiver: R,
                pub fn start(self: *@This()) void {
                    if (self.release.fail) return self.receiver.setError(error.ReleaseFailed);
                    self.receiver.setValue(&.{});
                }
                pub fn cleanup(self: *@This(), continuation: anytype) void {
                    self.release.cleaned.* += 1;
                    continuation.run();
                }
            };
        }
    };
    const Producer = struct {
        next: u8 = 0,
        release: Release,
        pub fn pull(self: *@This()) ex.Just(.{?u8}) {
            self.next += 1;
            return ex.just(.{@as(?u8, if (self.next <= 3) self.next else null)});
        }
        pub fn retire(self: *@This()) ex.Sender(Release) {
            return ex.asSender(self.release);
        }
    };
    const Check = struct {
        cleaned: *usize,
        item: u8,
        pub fn call(self: @This()) !void {
            try t.expectEqual(@as(usize, self.item - 1), self.cleaned.*);
        }
    };
    const Handle = struct {
        cleaned: *usize,
        pub fn call(self: @This(), item: u8) ex.Just(.{}).Then(Check, .{}) {
            return ex.just(.{}).then(Check, .{ self.cleaned, item });
        }
    };
    var cleaned: usize = 0;
    const sink = ex.sink.push(Handle, .{&cleaned});
    var producer = Producer{ .release = .{ .cleaned = &cleaned, .fail = false } };
    _ = try ex.sender(producer, ex.pipe.identity(), sink).syncWait(.{});
    try t.expectEqual(3, cleaned);

    cleaned = 0;
    producer.release.fail = true;
    try t.expectError(error.ReleaseFailed, ex.sender(ex.source.fromPull(producer), ex.pipe.identity(), sink).syncWait(.{}));
    try t.expectEqual(1, cleaned);
}

test "an explicit borrowed writer accepts values backed by stable caller storage" {
    var queue = try ex.sync.Channel([]const u8).init(t.allocator, 1);
    defer queue.deinit();
    defer queue.drain();
    const item = "caller storage";
    const input = ex.source.fromSlice([]const u8, &.{item});
    _ = try ex.sender(input, ex.pipe.identity(), queue.borrowedWriter()).syncWait(.{});
    try t.expectEqualStrings(item, (try queue.receive().syncWait(.{})).?[0].?);
    try t.expectEqual(null, (try queue.receive().syncWait(.{})).?[0]);
}

test "sync.channel drains owned items after child cleanup on every completion path" {
    const Owned = ex.net.OwnedMessage(void);
    const QueueView = ex.sync.ChannelView(Owned);
    const Outcome = enum { value, err, stopped, factory_error };
    const Work = struct {
        queue: QueueView,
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
                        .value => self.receiver.setValue(&.{42}),
                        .err => self.receiver.setError(error.WorkFailed),
                        .stopped => self.receiver.setStopped(),
                        .factory_error => unreachable,
                    }
                }
                pub fn cleanup(self: *@This(), continuation: anytype) void {
                    std.debug.assert(self.work.queue.channel.count == 1);
                    self.work.cleaned.* += 1;
                    continuation.run();
                }
            };
        }
    };
    const Handler = struct {
        cleaned: *usize,
        outcome: Outcome,
        pub fn call(self: @This(), queue: QueueView) !ex.Sender(Work) {
            var item = try Owned.init(t.allocator, .{ .payload = "queued" });
            defer item.deinit();
            _ = try queue.writer().push(&item).syncWait(.{});
            if (self.outcome == .factory_error) return error.FactoryFailed;
            return ex.asSender(Work{ .queue = queue, .cleaned = self.cleaned, .outcome = self.outcome });
        }
    };

    var allocator = std.testing.FailingAllocator.init(t.allocator, .{});
    var cleaned: usize = 0;
    const scope = ex.sync.channel(Owned, .{ .capacity = 1, .allocator = allocator.allocator() })
        .letValue(Handler, .{ .cleaned = &cleaned, .outcome = .value })
        .retire();
    var result: Terminal(@TypeOf(scope).Values) = .{};
    var operation: Connection(@TypeOf(scope)) = undefined;
    ex.connectInto(&operation, scope, &result);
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

test "Port.pull and Port.push are mirror-symmetric for sync, async, and stateful callbacks" {
    const Accumulate = struct {
        fn add(total: *u32, value: u32) void {
            total.* += value;
        }
        fn failOnZero(seen: *usize, value: u32) !void {
            if (value == 0) return error.ZeroItem;
            seen.* += 1;
        }
    };
    const Counter = struct {
        next: u32 = 1,
        limit: u32,
        pub fn call(self: *@This()) ?u32 {
            if (self.next > self.limit) return null;
            const value = self.next;
            self.next += 1;
            return value;
        }
    };
    const AsyncCounter = struct {
        next: u32 = 1,
        limit: u32,
        pub fn call(self: *@This()) ex.Just(.{?u32}) {
            if (self.next > self.limit) return ex.just(.{@as(?u32, null)});
            const value = self.next;
            self.next += 1;
            return ex.just(.{@as(?u32, value)});
        }
    };
    const Collect = struct {
        total: *u32,
        seen: usize = 0,
        pub fn call(self: *@This(), value: u32) void {
            self.seen += 1;
            self.total.* += value;
        }
    };

    const pull_sync = ex.source.pull(Counter, .{ .limit = 4 });
    const pull_async = ex.Port.pull(AsyncCounter, .{ .limit = 4 });
    var sum_sync: u32 = 0;
    const push_fn = ex.sink.push(Accumulate.add, .{&sum_sync});
    try t.expect(ex.Port.isPull(@TypeOf(pull_sync)));
    try t.expect(ex.Port.isPull(@TypeOf(pull_async)));
    try t.expect(ex.Port.isPush(@TypeOf(push_fn)));
    try t.expect(!ex.Port.isPush(@TypeOf(pull_sync)));
    try t.expect(!ex.Port.isPull(@TypeOf(push_fn)));

    const Scale = struct {
        fn mul(factor: u32, v: u32) u32 {
            return factor * v;
        }
        fn min(threshold: u32, v: u32) bool {
            return v >= threshold;
        }
    };
    _ = try ex.sender(
        pull_sync,
        ex.pipe.filter(Scale.min, .{2}).map(Scale.mul, .{10}),
        push_fn,
    ).syncWait(.{});
    try t.expectEqual(@as(u32, 90), sum_sync);

    var sum_async: u32 = 0;
    _ = try ex.sender(pull_async, ex.pipe.identity(), ex.Port.push(Collect, .{ .total = &sum_async })).syncWait(.{});
    try t.expectEqual(@as(u32, 10), sum_async);

    var seen: usize = 0;
    const with_zero = ex.source.fromSlice(u32, &.{ 1, 2, 0, 3 });
    try t.expectError(
        error.ZeroItem,
        ex.sender(with_zero, ex.pipe.identity(), ex.sink.push(Accumulate.failOnZero, .{&seen})).syncWait(.{}),
    );
    try t.expectEqual(@as(usize, 2), seen);
}

test "fromPull keeps pull operation alive across pipe and sink push" {
    const PermitTicket = ex.sync.Semaphore.PermitTicket;
    const Item = struct {
        id: u32,
        ticket: PermitTicket,
    };
    const Helpers = struct {
        fn checkLimit(next: *u32, limit: u32) !u32 {
            if (next.* >= limit) return error.Done;
            const id = next.*;
            next.* += 1;
            return id;
        }
        fn acquireForId(sem: *ex.sync.Semaphore, id: u32) ex.sync.Semaphore.AcquirePermit.Then(pack, .{u32}) {
            return sem.acquirePermit().then(pack, .{id});
        }
        fn pack(id: u32, ticket: PermitTicket) ?Item {
            return .{ .id = id, .ticket = ticket };
        }
        fn endOnDone(err: anyerror) !?Item {
            if (err == error.Done) return null;
            return err;
        }
        fn pullOne(sem: *ex.sync.Semaphore, next: *u32, limit: u32) ex.Just(.{})
            .Then(checkLimit, .{ *u32, u32 })
            .LetValue(acquireForId, .{*ex.sync.Semaphore})
            .UponError(endOnDone, .{}) {
            return ex.just(.{})
                .then(checkLimit, .{ next, limit })
                .letValue(acquireForId, .{sem})
                .uponError(endOnDone, .{});
        }
        fn isOdd(item: Item) bool {
            return item.id % 2 == 1;
        }
        fn takeAndRecord(sum: *u32, taken: *usize, item: Item) !void {
            var permit = try item.ticket.take();
            defer permit.release();
            sum.* += item.id;
            taken.* += 1;
        }
    };

    var sem = try ex.sync.Semaphore.init(1, 1);
    var next: u32 = 0;
    var sum: u32 = 0;
    var taken: usize = 0;

    _ = try ex.sender(
        ex.source.pull(Helpers.pullOne, .{ &sem, &next, @as(u32, 4) }),
        ex.pipe.filter(Helpers.isOdd, .{}),
        ex.sink.push(Helpers.takeAndRecord, .{ &sum, &taken }),
    ).syncWait(.{});

    try t.expectEqual(@as(u32, 4), next);
    try t.expectEqual(@as(usize, 2), taken);
    try t.expectEqual(@as(u32, 4), sum);
    try t.expectEqual(@as(usize, 1), sem.available);
}
