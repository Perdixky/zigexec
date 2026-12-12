//! Adapt sources built from a single optional-value read operation.
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const types = @import("../types.zig");
const immediate = @import("../senders/immediate.zig");
const traits = @import("../detail/completion_traits.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
pub const Flow = @import("root.zig").Flow;
const port = @import("port.zig");
const Empty = @Tuple(&.{});
const FlowValues = @Tuple(&.{Flow});

pub const Guarded = @import("../io/guarded_source.zig").Guarded;
pub const pull = port.pull;
pub const Pull = port.Pull;

/// Adapt a stateful producer declaring `pull()` (and optional `commitItem`,
/// `retire`, `earlyEnd`, `finish`) into a `feed`-based pull port.
pub fn fromPull(producer: anytype) FromPull(@TypeOf(producer)) {
    return .{ .producer = producer };
}

/// Each producer lives in one operation. A read's item remains valid until its
/// downstream operation and optional retire sender have completed cleanup.
pub fn FromPull(comptime Producer: type) type {
    const Read = @TypeOf(@as(*Producer, undefined).pull());
    if (!diagnostics.isSender(Read)) @compileError("zigexec.source.fromPull: pull must return a sender");
    const fields = @typeInfo(Read.Values).@"struct".field_types;
    if (fields.len != 1 or @typeInfo(fields[0]) != .optional)
        @compileError("zigexec.source.fromPull: pull must return one optional item (?T)");
    const T = @typeInfo(fields[0]).optional.child;
    const has_retire = @hasDecl(Producer, "retire");
    const Release = if (has_retire) @TypeOf(@as(*Producer, undefined).retire()) else void;

    return struct {
        producer: Producer,
        pub const port_direction: port.Direction = .pull;
        pub const Item = T;
        const Self = @This();

        pub fn Feed(comptime Consumer: type) type {
            return fluent.Sender(Loop(Consumer));
        }
        pub fn feed(self: Self, consumer: anytype) Feed(@TypeOf(consumer)) {
            return fluent.asSender(Loop(@TypeOf(consumer)){ .producer = self.producer, .consumer = consumer });
        }

        fn Loop(comptime Consumer: type) type {
            const Push = @TypeOf(@as(Consumer, undefined).push(@as(T, undefined)));
            if (!diagnostics.isSender(Push) or Push.Values != FlowValues)
                @compileError("zigexec.source.pull: consumer.push must return a sender completing with ex.source.Flow");
            const Finish = @TypeOf(@as(Consumer, undefined).finish());
            return struct {
                producer: Producer,
                consumer: Consumer,
                pub const Values = Finish.Values;
                pub const can_error = traits.canError(Read) or traits.canError(Push) or traits.canError(Finish) or
                    (has_retire and traits.canError(Release)) or
                    (@hasDecl(Producer, "finish") and traits.fallible(@import("pipe.zig").Return(Producer.finish)));

                pub fn Operation(comptime R: type) type {
                    return struct {
                        producer: Producer,
                        consumer: Consumer,
                        receiver: core.TypedReceiver(Values, R),
                        result: core.Completion(Values) = undefined,
                        read: core.OperationOf(Read, Child(Read, .read)) = undefined,
                        active: union {
                            push: core.OperationOf(Push, Child(Push, .push)),
                            release: if (has_retire) core.OperationOf(Release, Child(Release, .release)) else void,
                            finish: core.OperationOf(Finish, Child(Finish, .finish)),
                        } = undefined,
                        ending: ?core.Completion(Empty) = null,
                        read_next: AfterReadCleanup = undefined,
                        push_result: core.Completion(FlowValues) = undefined,
                        release_result: if (has_retire) core.Completion(Release.Values) else void = undefined,
                        task: Task = .{ .run = resumeRead },
                        const Op = @This();
                        const Phase = enum { read, push, release, finish };
                        const AfterReadCleanup = union(enum) {
                            end: core.Completion(Empty),
                            retire: ?core.Completion(Empty),
                        };
                        fn onReadCleaned(self: *Op) void {
                            switch (self.read_next) {
                                .end => |result| self.end(result),
                                .retire => |result| self.retireItem(result),
                            }
                        }

                        pub fn start(self: *Op) void {
                            self.schedule();
                        }
                        fn schedule(self: *Op) void {
                            (Trampoline{}).submit(&self.task);
                        }
                        fn resumeRead(task: *Task) void {
                            const self: *Op = @fieldParentPtr("task", task);
                            if (self.receiver.getEnv().stop_token.stopRequested()) return self.end(.stopped);
                            if (@hasDecl(Consumer, "wantsInput") and !self.consumer.wantsInput())
                                return self.end(.{ .value = .{} });
                            core.connectChild(&self.read, self.producer.pull(), Child(Read, .read){ .op = self });
                            self.read.start();
                        }
                        fn launch(self: *Op, comptime phase: Phase, child: anytype) void {
                            const name = @tagName(phase);
                            self.active = @unionInit(@TypeOf(self.active), name, undefined);
                            const slot = &@field(self.active, name);
                            core.connectChild(slot, child, Child(@TypeOf(child), phase){ .op = self });
                            slot.start();
                        }
                        fn cleanupRead(self: *Op, next: AfterReadCleanup) void {
                            self.read_next = next;
                            core.cleanupOperation(&self.read, core.CleanupContinuation.init(self, onReadCleaned));
                        }
                        fn retireItem(self: *Op, result: ?core.Completion(Empty)) void {
                            if (has_retire) {
                                self.ending = result;
                                return self.launch(.release, self.producer.retire());
                            }
                            self.afterRelease(result);
                        }
                        fn afterRelease(self: *Op, result: ?core.Completion(Empty)) void {
                            if (result) |end_result| {
                                if (@hasDecl(Producer, "earlyEnd")) self.producer.earlyEnd();
                                return self.end(end_result);
                            }
                            self.schedule();
                        }
                        fn end(self: *Op, result: core.Completion(Empty)) void {
                            if (@hasDecl(Producer, "finish"))
                                @as(anyerror!void, self.producer.finish()) catch |err| return self.receiver.setError(err);
                            switch (result) {
                                .err => |err| self.receiver.setError(err),
                                .stopped => self.receiver.setStopped(),
                                .value => {
                                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                                    self.launch(.finish, self.consumer.finish());
                                },
                            }
                        }
                        fn onRead(self: *Op, result: core.Completion(Read.Values)) void {
                            const item = switch (result) {
                                .value => |values| values[0] orelse return self.cleanupRead(.{ .end = .{ .value = .{} } }),
                                .err => |err| return self.cleanupRead(.{ .end = .{ .err = err } }),
                                .stopped => return self.cleanupRead(.{ .end = .stopped }),
                            };
                            if (self.receiver.getEnv().stop_token.stopRequested())
                                return self.cleanupRead(.{ .retire = .stopped });
                            if (@hasDecl(Producer, "commitItem")) self.producer.commitItem();
                            self.launch(.push, self.consumer.push(item));
                        }
                        fn afterPush(self: *Op, result: core.Completion(FlowValues)) void {
                            self.cleanupRead(.{ .retire = switch (result) {
                                .value => |values| if (values[0] == .more) null else .{ .value = .{} },
                                .err => |err| .{ .err = err },
                                .stopped => .stopped,
                            } });
                        }
                        fn Child(comptime S: type, comptime phase: Phase) type {
                            return struct {
                                op: *Op,
                                pub fn getEnv(self: @This()) if (phase == .release) core.UnstoppableEnv else core.EnvOf(R) {
                                    const env = self.op.receiver.getEnv();
                                    return if (phase == .release) env.withStopToken(core.NeverStopToken{}) else env;
                                }
                                pub fn setValue(self: @This(), values: *const S.Values) void {
                                    self.retire(.{ .value = values.* });
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.retire(.{ .err = err });
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.retire(.stopped);
                                }
                                fn retire(self: @This(), result: core.Completion(S.Values)) void {
                                    if (comptime phase == .read) return self.op.onRead(result);
                                    switch (phase) {
                                        .push => self.op.push_result = result,
                                        .release => self.op.release_result = result,
                                        .finish => self.op.result = result,
                                        .read => unreachable,
                                    }
                                    core.cleanupOperation(&@field(self.op.active, @tagName(phase)), core.CleanupContinuation.init(self.op, onRetired));
                                }
                                fn onRetired(op: *Op) void {
                                    switch (phase) {
                                        .read => unreachable,
                                        .push => op.afterPush(op.push_result),
                                        .release => op.afterRelease(switch (op.release_result) {
                                            .value => op.ending,
                                            .err => |err| .{ .err = err },
                                            .stopped => .stopped,
                                        }),
                                        .finish => op.receiver.complete(&op.result),
                                    }
                                }
                            };
                        }
                    };
                }
                pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                    out.* = .{ .producer = self.producer, .consumer = self.consumer, .receiver = .init(receiver) };
                }
            };
        }
    };
}

/// A slice source borrows its inputs for the duration of the operation.
pub fn fromSlice(comptime T: type, items: []const T) FromPull(Slice(T)) {
    return fromPull(Slice(T){ .items = items });
}

fn Slice(comptime T: type) type {
    return struct {
        items: []const T,
        index: usize = 0,
        pub fn pull(self: *@This()) types.Just(.{?T}) {
            if (self.index == self.items.len) return fluent.asSender(immediate.just(.{@as(?T, null)}));
            const item = self.items[self.index];
            self.index += 1;
            return fluent.asSender(immediate.just(.{@as(?T, item)}));
        }
    };
}
