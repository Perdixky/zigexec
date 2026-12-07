const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");

/// Adapt a stateful producer of senders returning one optional value. The
/// producer owns borrowed item storage until retire, and its resources until
/// finish. Pull, acknowledgement, and retire operations are cleaned up before
/// their storage is reused.
pub fn Pull(comptime Producer: type) type {
    const Read = @TypeOf(@as(*Producer, undefined).pull());
    const T = @typeInfo(@FieldType(Read.Values, "0")).optional.child;
    const has_retire = @hasDecl(Producer, "retire");
    const Release = if (has_retire) @TypeOf(@as(*Producer, undefined).retire()) else void;
    return struct {
        producer: Producer,
        pub const Item = ex.Just(.{T});
        const Self = @This();

        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .producer = self.producer, .receiver = receiver };
        }

        pub fn Subscription(comptime R: type) type {
            const Ack = if (@typeInfo(R) == .@"struct" and @hasDecl(R, "Next")) R.Next else @TypeOf(@as(R, undefined).setNext(@as(Item, undefined)));
            return struct {
                producer: Producer,
                receiver: R,
                child: ex.meta.OperationOf(Read, ReadReceiver) = undefined,
                ack: ex.meta.OperationOf(Ack, AckReceiver) = undefined,
                release: if (has_retire) ex.meta.OperationOf(Release, ReleaseReceiver) else void = undefined,
                ending: ?End = null,
                task: ex.ScheduleTask = .{ .run = resumePull },
                const Op = @This();
                const End = ex.Completion(ex.Values(.{}));

                pub fn start(self: *Op) void {
                    self.schedule();
                }
                fn schedule(self: *Op) void {
                    (ex.TrampolineScheduler{}).submit(&self.task) catch |err| switch (err) {};
                }
                fn resumePull(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                    const sender = self.producer.pull();
                    core.connectChild(&self.child, sender, ReadReceiver{ .op = self });
                    self.child.start();
                }
                fn retireItem(self: *Op, result: ?End) void {
                    if (has_retire) {
                        self.ending = result;
                        const sender = self.producer.retire();
                        core.connectChild(&self.release, sender, ReleaseReceiver{ .op = self });
                        return self.release.start();
                    }
                    self.afterRelease(result);
                }
                fn afterRelease(self: *Op, result: ?End) void {
                    if (result) |end| return self.finish(end);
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
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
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
                    fn retire(self: @This(), result: ex.Completion(Read.Values)) void {
                        ex.cleanupOperation(&self.op.child, Retired{ .op = self.op, .result = result });
                    }
                    const Retired = struct {
                        op: *Op,
                        result: ex.Completion(Read.Values),
                        pub fn run(self: @This()) void {
                            const op = self.op;
                            const item = switch (self.result) {
                                .value => |values| values[0] orelse return op.finish(.{ .value = .{} }),
                                .err => |err| return op.finish(.{ .err = err }),
                                .stopped => return op.finish(.stopped),
                            };
                            if (op.receiver.getEnv().stop_token.stopRequested()) return op.retireItem(.stopped);
                            const ack = op.receiver.setNext(ex.just(.{item}));
                            core.connectChild(&op.ack, ack, AckReceiver{ .op = op });
                            op.ack.start();
                        }
                    };
                };

                const ReleaseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) ex.UnstoppableEnv {
                        return self.op.receiver.getEnv().withStopToken(ex.NeverStopToken{});
                    }
                    pub fn setValue(self: @This(), _: *const ex.Values(.{})) void {
                        self.retire(self.op.ending);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        const previous = self.op.ending;
                        self.retire(if (previous != null and previous.? == .err) previous.? else .{ .err = err });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(.stopped);
                    }
                    fn retire(self: @This(), result: ?End) void {
                        ex.cleanupOperation(&self.op.release, Retired{ .op = self.op, .result = result });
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
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), _: *const ex.Values(.{})) void {
                        self.retire(null);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.retire(.{ .err = err });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(.{ .value = .{} });
                    }
                    fn retire(self: @This(), result: ?End) void {
                        ex.cleanupOperation(&self.op.ack, Retired{ .op = self.op, .result = result });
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
