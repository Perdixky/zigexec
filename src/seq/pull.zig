const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const traits = @import("../detail/completion_traits.zig");
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const immediate = @import("../senders/immediate.zig");
const seq = @import("protocol.zig");
const Empty = @Tuple(&.{});

/// Adapt a stateful producer of senders returning one optional value. The
/// producer owns borrowed item storage until retire, and its resources until
/// finish. Pull, acknowledgement, and retire operations are cleaned up before
/// their storage is reused.
pub fn Pull(comptime Producer: type) type {
    const Read = @TypeOf(@as(*Producer, undefined).pull());
    const read_fields = @typeInfo(Read.Values).@"struct".field_types;
    if (read_fields.len != 1 or @typeInfo(read_fields[0]) != .optional)
        @compileError("zigexec.seq.Pull: producer.pull() must return a sender completing with one optional value (?T)");
    const T = @typeInfo(read_fields[0]).optional.child;
    const has_retire = @hasDecl(Producer, "retire");
    const Release = if (has_retire) @TypeOf(@as(*Producer, undefined).retire()) else void;
    return struct {
        producer: Producer,
        pub const Item = fluent.Sender(immediate.ImmediateKind(@Tuple(&.{T}), .value));
        pub const can_error = traits.canError(Read) or (has_retire and traits.canError(Release));
        const Self = @This();

        const SequenceMethods = @import("methods.zig").Methods(@This());
        pub const TransformEach = SequenceMethods.TransformEach;
        pub const transformEach = SequenceMethods.transformEach;
        pub const IgnoreAllValues = SequenceMethods.IgnoreAllValues;
        pub const ignoreAllValues = SequenceMethods.ignoreAllValues;

        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .producer = self.producer, .receiver = receiver };
        }

        pub fn Subscription(comptime R: type) type {
            const Ack = seq.NextSender(R, Item);
            return struct {
                producer: Producer,
                receiver: R,
                // Pull, ack, and release have strictly disjoint lifetimes (each is
                // cleaned up before the next is connected), so they share one union.
                phase: union {
                    child: core.OperationOf(Read, ReadReceiver),
                    ack: core.OperationOf(Ack, AckReceiver),
                    release: if (has_retire) core.OperationOf(Release, ReleaseReceiver) else void,
                } = undefined,
                ending: ?End = null,
                task: Task = .{ .run = resumePull },
                started: StartGuard = .{},
                const Op = @This();
                const End = core.Completion(Empty);

                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.schedule();
                }
                fn schedule(self: *Op) void {
                    (Trampoline{}).submit(&self.task);
                }
                fn resumePull(task: *Task) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                    const sender = self.producer.pull();
                    self.phase = .{ .child = undefined };
                    core.connectChild(&self.phase.child, sender, ReadReceiver{ .op = self });
                    self.phase.child.start();
                }
                fn retireItem(self: *Op, result: ?End) void {
                    if (has_retire) {
                        self.ending = result;
                        const sender = self.producer.retire();
                        self.phase = .{ .release = undefined };
                        core.connectChild(&self.phase.release, sender, ReleaseReceiver{ .op = self });
                        return self.phase.release.start();
                    }
                    self.afterRelease(result);
                }
                fn afterRelease(self: *Op, result: ?End) void {
                    if (result) |end| {
                        if (@hasDecl(Producer, "earlyEnd")) self.producer.earlyEnd();
                        return self.finish(end);
                    }
                    self.schedule();
                }
                fn finish(self: *Op, result: End) void {
                    if (@hasDecl(Producer, "finish")) self.producer.finish();
                    switch (result) {
                        .value => self.receiver.setValue(&.{}),
                        .err => |err| self.receiver.setError(err),
                        .stopped => self.receiver.setStopped(),
                    }
                }

                const ReadReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) core.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), values: *const Read.Values) void {
                        self.retire(.{ .value = values.* });
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.retire(.{ .err = err });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(.stopped);
                    }
                    fn retire(self: @This(), result: core.Completion(Read.Values)) void {
                        core.cleanupOperation(&self.op.phase.child, Retired{ .op = self.op, .result = result });
                    }
                    const Retired = struct {
                        op: *Op,
                        result: core.Completion(Read.Values),
                        pub fn run(self: @This()) void {
                            const op = self.op;
                            const item = switch (self.result) {
                                .value => |values| values[0] orelse return op.finish(.{ .value = .{} }),
                                .err => |err| return op.finish(.{ .err = err }),
                                .stopped => return op.finish(.stopped),
                            };
                            if (op.receiver.getEnv().stop_token.stopRequested()) return op.retireItem(.stopped);
                            if (@hasDecl(Producer, "commitItem")) op.producer.commitItem();
                            const ack = op.receiver.setNext(fluent.asSender(immediate.just(.{item})));
                            op.phase = .{ .ack = undefined };
                            core.connectChild(&op.phase.ack, ack, AckReceiver{ .op = op });
                            op.phase.ack.start();
                        }
                    };
                };

                const ReleaseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) core.UnstoppableEnv {
                        return self.op.receiver.getEnv().withStopToken(core.NeverStopToken{});
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
                        self.retire(self.op.ending);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.retire(.{ .err = err });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(.stopped);
                    }
                    fn retire(self: @This(), result: ?End) void {
                        core.cleanupOperation(&self.op.phase.release, Retired{ .op = self.op, .result = result });
                    }
                    const Retired = struct {
                        op: *Op,
                        result: ?End,
                        pub fn run(self: @This()) void {
                            self.op.afterRelease(self.result);
                        }
                    };
                };

                const AckReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) core.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
                        self.retire(null);
                    }
                    pub fn setError(_: @This(), _: anyerror) void {
                        unreachable;
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(if (self.getEnv().stop_token.stopRequested()) .stopped else .{ .value = .{} });
                    }
                    fn retire(self: @This(), result: ?End) void {
                        core.cleanupOperation(&self.op.phase.ack, Retired{ .op = self.op, .result = result });
                    }
                    const Retired = struct {
                        op: *Op,
                        result: ?End,
                        pub fn run(self: @This()) void {
                            self.op.retireItem(self.result);
                        }
                    };
                };
            };
        }
    };
}

const ex = @import("../root.zig");
const CleanupProbe = struct {
    counter: *usize,
    terminal: enum { value, err, stopped } = .value,
    pub const Values = ex.Values(.{});

    pub fn Operation(comptime R: type) type {
        return struct {
            spec: CleanupProbe,
            receiver: R,

            pub fn start(self: *@This()) void {
                switch (self.spec.terminal) {
                    .value => self.receiver.setValue(&.{}),
                    .err => self.receiver.setError(error.ReleaseFailed),
                    .stopped => self.receiver.setStopped(),
                }
            }
            pub fn cleanup(self: *@This(), continuation: anytype) void {
                self.spec.counter.* += 1;
                continuation.run();
            }
        };
    }
    pub fn connectInto(self: CleanupProbe, out: anytype, receiver: anytype) void {
        out.* = .{ .spec = self, .receiver = receiver };
    }
};

test "Pull cleans up every retire sender before reuse or terminal completion" {
    const Producer = struct {
        release: CleanupProbe,
        next: u8 = 0,

        pub fn pull(self: *@This()) ex.Just(.{?u8}) {
            self.next += 1;
            return ex.just(.{@as(?u8, if (self.next <= 3) self.next else null)});
        }
        pub fn retire(self: *@This()) ex.Sender(CleanupProbe) {
            return ex.asSender(self.release);
        }
    };
    const Check = struct {
        counter: *usize,
        pub fn call(self: @This(), item: u8) !ex.Just(.{}) {
            try std.testing.expectEqual(@as(usize, item - 1), self.counter.*);
            return ex.just(.{});
        }
    };
    var cleaned: usize = 0;
    const sequence: Pull(Producer) = .{ .producer = .{ .release = .{ .counter = &cleaned } } };
    _ = try sequence.transformEach(ex.upstream().letValue(Check, .{ .counter = &cleaned })).ignoreAllValues().syncWait(.{});
    try std.testing.expectEqual(3, cleaned);

    var failing = sequence;
    cleaned = 0;
    failing.producer.release.terminal = .err;
    try std.testing.expectError(error.ReleaseFailed, failing.transformEach(ex.upstream().letValue(Check, .{ .counter = &cleaned })).ignoreAllValues().syncWait(.{}));
    try std.testing.expectEqual(1, cleaned);

    const FailItem = struct {
        pub fn call(_: @This(), _: u8) anyerror!void {
            return error.ItemFailed;
        }
    };
    const item = ex.upstream().then(FailItem, .{});
    try std.testing.expectError(error.ItemFailed, sequence.transformEach(item).ignoreAllValues().syncWait(.{}));
    // Outer error/stopped take precedence even after the item recorded a failure.
    try std.testing.expectError(error.ReleaseFailed, failing.transformEach(item).ignoreAllValues().syncWait(.{}));
    failing.producer.release.terminal = .stopped;
    try std.testing.expectEqual(null, try failing.transformEach(item).ignoreAllValues().syncWait(.{}));

    cleaned = 0;
    failing.producer.release.terminal = .stopped;
    try std.testing.expectEqual(null, try failing.transformEach(ex.upstream().letValue(Check, .{ .counter = &cleaned })).ignoreAllValues().syncWait(.{}));
    try std.testing.expectEqual(1, cleaned);
}
