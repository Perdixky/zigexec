//! A pipeline completes once, with the result of its sink.
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const traits = @import("../detail/completion_traits.zig");
const Task = @import("../detail/task.zig").Task;
const Trampoline = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const pipe = @import("pipe.zig");
const port = @import("port.zig");
const source_mod = @import("source.zig");

pub const Flow = enum { more, end_input };
const FlowValues = @Tuple(&.{Flow});
const Empty = @Tuple(&.{});

pub fn Sender(comptime Source: type, comptime Pipe: type, comptime Sink: type) type {
    return fluent.Sender(Pipeline(Source, Pipe, Sink));
}

pub fn sender(source: anytype, transform: anytype, sink: anytype) Sender(@TypeOf(source), @TypeOf(transform), @TypeOf(sink)) {
    return fluent.asSender(Pipeline(@TypeOf(source), @TypeOf(transform), @TypeOf(sink)){
        .source = source,
        .transform = transform,
        .sink = sink,
    });
}

fn Pipeline(comptime Source: type, comptime Pipe: type, comptime Sink: type) type {
    if (port.directionOf(Source) == .push)
        @compileError("zigexec.sender: expected a pull port (source), got a push port (sink)");
    if (port.directionOf(Sink) == .pull)
        @compileError("zigexec.sender: expected a push port (sink), got a pull port (source)");
    const has_feed = @typeInfo(Source) == .@"struct" and @hasDecl(Source, "feed");
    const has_pull = @typeInfo(Source) == .@"struct" and @hasDecl(Source, "pull");
    if (has_feed) {
        if (!@hasDecl(Source, "Item"))
            @compileError("zigexec.sender: source must declare pull() or Item and feed(consumer)");
    } else if (!has_pull) {
        @compileError("zigexec.sender: source must declare pull() or Item and feed(consumer)");
    }
    const AdaptedSource = if (has_feed) Source else source_mod.FromPull(Source);
    if (!@hasDecl(Pipe, "State") or !@hasDecl(Pipe, "init"))
        @compileError("zigexec.sender: pipe must declare State(Input) and init(Input)");
    const Cursor = Pipe.State(AdaptedSource.Item);
    if (!@hasDecl(Cursor, "Output") or !@hasDecl(Cursor, "accept") or !@hasDecl(Cursor, "endInput") or !@hasDecl(Cursor, "step"))
        @compileError("zigexec.sender: pipe state must declare Output, accept, endInput, and step");
    const State = Consumer(Cursor, Sink);
    const Feed = @TypeOf(@as(AdaptedSource, undefined).feed(@as(State, undefined)));
    if (!diagnostics.isSender(Feed) or Feed.Values != State.Finish.Values)
        @compileError("zigexec.sender: source.feed must return a sender with consumer.finish's success values");
    return struct {
        source: Source,
        transform: Pipe,
        sink: Sink,
        pub const Values = Feed.Values;
        pub const can_error = traits.canError(Feed);

        pub fn Operation(comptime R: type) type {
            return struct {
                transform: Pipe,
                state: State.Data,
                child: core.OperationOf(Feed, R) = undefined,

                pub fn start(self: *@This()) void {
                    self.state.cursor = self.transform.init(AdaptedSource.Item);
                    self.child.start();
                }
                pub fn cleanup(self: *@This(), continuation: anytype) void {
                    core.cleanupOperation(&self.child, continuation);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .transform = self.transform, .state = .{ .sink = self.sink } };
            const adapted = if (comptime has_feed) self.source else source_mod.fromPull(self.source);
            core.connectChild(&out.child, adapted.feed(State{ .data = &out.state }), receiver);
        }
    };
}

fn Consumer(comptime Cursor: type, comptime Sink: type) type {
    if (!@hasDecl(Sink, "push") or !@hasDecl(Sink, "finish"))
        @compileError("zigexec.sender: sink must declare push(output) and finish()");
    const Write = @TypeOf(@as(*Sink, undefined).push(@as(Cursor.Output, undefined)));
    if (!diagnostics.isSender(Write) or Write.Values != Empty)
        @compileError("zigexec.sender: sink.push must return a sender with empty success values");
    const FinishSink = @TypeOf(@as(*Sink, undefined).finish());
    if (!diagnostics.isSender(FinishSink))
        @compileError("zigexec.sender: sink.finish must return a sender");
    if (@import("../execution/borrowed_result.zig").contains(FinishSink.Values))
        @compileError("zigexec.sender: sink.finish success values must survive sink cleanup; take borrowed results in the sink");

    return struct {
        data: *Data,
        const Self = @This();
        const Data = struct {
            cursor: Cursor = undefined,
            sink: Sink,
            done: bool = false,
        };
        const Input = pipe.Argument(Cursor.accept);
        const Push = fluent.Sender(Drive(false));
        const Finish = fluent.Sender(Drive(true));

        pub fn push(self: Self, input: Input) Push {
            return fluent.asSender(Drive(false){ .data = self.data, .input = input });
        }
        pub fn finish(self: Self) Finish {
            return fluent.asSender(Drive(true){ .data = self.data, .input = {} });
        }
        pub fn wantsInput(self: Self) bool {
            if (@hasDecl(Cursor, "wantsInput")) return self.data.cursor.wantsInput();
            return true;
        }

        fn Drive(comptime finishing: bool) type {
            return struct {
                data: *Data,
                input: if (finishing) void else Input,
                pub const Values = if (finishing) FinishSink.Values else FlowValues;
                pub const can_error = traits.canError(Write) or
                    finishing or
                    traits.fallible(pipe.Return(Cursor.step)) or
                    (if (finishing) traits.fallible(pipe.Return(Cursor.endInput)) else traits.fallible(pipe.Return(Cursor.accept)));

                pub fn Operation(comptime R: type) type {
                    return struct {
                        data: *Data,
                        input: if (finishing) void else Input,
                        receiver: core.TypedReceiver(Values, R),
                        result: core.Completion(Values) = undefined,
                        active: union {
                            write: core.OperationOf(Write, WriteReceiver),
                            finish: if (finishing) core.OperationOf(FinishSink, FinishReceiver) else void,
                        } = undefined,
                        task: Task = .{ .run = resumeDrive },
                        const Op = @This();

                        pub fn start(self: *Op) void {
                            if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                            if (!self.data.done) {
                                if (finishing) {
                                    @as(anyerror!void, self.data.cursor.endInput()) catch |err| return self.receiver.setError(err);
                                } else {
                                    @as(anyerror!void, self.data.cursor.accept(self.input)) catch |err| return self.receiver.setError(err);
                                }
                            }
                            self.advance();
                        }
                        fn advance(self: *Op) void {
                            if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                            if (!self.data.done) {
                                const step = @as(anyerror!pipe.Step(Cursor.Output), self.data.cursor.step()) catch |err| return self.receiver.setError(err);
                                switch (step) {
                                    .need_input => {
                                        if (finishing) return self.receiver.setError(error.PipeRequestedInputAfterEnd);
                                        if (!finishing) return self.receiver.setValue(&.{.more});
                                    },
                                    .done => self.data.done = true,
                                    .output => |output| {
                                        const write = self.data.sink.push(output);
                                        self.active = .{ .write = undefined };
                                        core.connectChild(&self.active.write, write, WriteReceiver{ .op = self });
                                        return self.active.write.start();
                                    },
                                }
                            }
                            if (finishing) {
                                const finish_sink = self.data.sink.finish();
                                self.active = .{ .finish = undefined };
                                core.connectChild(&self.active.finish, finish_sink, FinishReceiver{ .op = self });
                                self.active.finish.start();
                            } else self.receiver.setValue(&.{.end_input});
                        }
                        fn resumeDrive(task: *Task) void {
                            const self: *Op = @fieldParentPtr("task", task);
                            self.advance();
                        }
                        const WriteReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) core.EnvOf(R) {
                                return self.op.receiver.getEnv();
                            }
                            pub fn setValue(self: @This(), _: *const Empty) void {
                                self.retire(.{ .value = .{} });
                            }
                            pub fn setError(self: @This(), err: anyerror) void {
                                self.retire(.{ .err = err });
                            }
                            pub fn setStopped(self: @This()) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: @This(), result: core.Completion(Empty)) void {
                                core.cleanupOperation(&self.op.active.write, Retired{ .op = self.op, .result = result });
                            }
                            const Retired = struct {
                                op: *Op,
                                result: core.Completion(Empty),
                                pub fn run(self: @This()) void {
                                    switch (self.result) {
                                        .value => (Trampoline{}).submit(&self.op.task),
                                        .err => |err| self.op.receiver.setError(err),
                                        .stopped => self.op.receiver.setStopped(),
                                    }
                                }
                            };
                        };
                        const FinishReceiver = struct {
                            op: *Op,
                            pub fn getEnv(self: @This()) core.EnvOf(R) {
                                return self.op.receiver.getEnv();
                            }
                            pub fn setValue(self: @This(), values: *const Values) void {
                                self.retire(.{ .value = values.* });
                            }
                            pub fn setError(self: @This(), err: anyerror) void {
                                self.retire(.{ .err = err });
                            }
                            pub fn setStopped(self: @This()) void {
                                self.retire(.stopped);
                            }
                            fn retire(self: @This(), result: core.Completion(Values)) void {
                                core.cleanupOperation(&self.op.active.finish, Retired{ .op = self.op, .result = result });
                            }
                            const Retired = struct {
                                op: *Op,
                                result: core.Completion(Values),
                                pub fn run(self: @This()) void {
                                    self.op.result = self.result;
                                    self.op.receiver.complete(&self.op.result);
                                }
                            };
                        };
                    };
                }
                pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
                    out.* = .{ .data = self.data, .input = self.input, .receiver = .init(receiver) };
                }
            };
        }
    };
}
