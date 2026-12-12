const std = @import("std");
const fluent = @import("../execution/sender.zig");
const ScheduleTask = @import("../detail/task.zig").Task;
const TrampolineScheduler = @import("../schedulers/trampoline.zig").TrampolineScheduler;
const io = @import("root.zig");
const core = @import("../execution/protocol.zig");

pub const Options = struct { max_bytes: ?u64 = null };

pub fn Reader(comptime Context: type) type {
    return struct {
        context: Context,
        fd: i32,
        pub const ReadSome = io.ReadSome(Context);
        pub fn readSome(self: @This(), buffer: []u8) ReadSome {
            return io.readSome(self.context, self.fd, buffer, io.current_offset);
        }
    };
}

pub fn Writer(comptime Context: type) type {
    return struct {
        context: Context,
        fd: i32,
        pub const WriteAll = io.WriteAll(Context);
        pub fn writeAll(self: @This(), buffer: []const u8) WriteAll {
            return io.writeAll(self.context, self.fd, buffer, io.current_offset);
        }
    };
}

fn CopyImpl(comptime Source: type, comptime Destination: type) type {
    const Read = @TypeOf(@as(Source, undefined).readSome(undefined));
    const Write = @TypeOf(@as(Destination, undefined).writeAll(undefined));
    return struct {
        reader: Source,
        writer: Destination,
        scratch: []u8,
        options: Options,
        pub const Values = @Tuple(&.{u64});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: core.TypedReceiver(Values, R),
                child: union {
                    read: core.OperationOf(Read, ReadReceiver),
                    write: core.OperationOf(Write, WriteReceiver),
                } = undefined,
                completed: Values = .{0},
                chunk: usize = 0,
                pending_result: core.Completion(@Tuple(&.{usize})) = undefined,
                task: ScheduleTask = .{ .run = resumeCopy },
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (self.sender.scratch.len == 0) return self.receiver.setError(error.EmptyScratch);
                    self.advance();
                }
                fn advance(self: *Op) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const s = self.sender;
                    if (self.chunk != 0) {
                        self.child = .{ .write = undefined };
                        core.connectChild(&self.child.write, s.writer.writeAll(s.scratch[0..self.chunk]), WriteReceiver{ .op = self });
                        return self.child.write.start();
                    }
                    const remaining = (s.options.max_bytes orelse std.math.maxInt(u64)) - self.completed[0];
                    if (remaining == 0) return self.receiver.setValue(&self.completed);
                    const length: usize = @intCast(@min(s.scratch.len, remaining, std.math.maxInt(u32)));
                    self.child = .{ .read = undefined };
                    core.connectChild(&self.child.read, s.reader.readSome(s.scratch[0..length]), ReadReceiver{ .op = self });
                    self.child.read.start();
                }
                fn queue(self: *Op) void {
                    (TrampolineScheduler{}).submit(&self.task);
                }
                fn resumeCopy(task: *ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    self.advance();
                }
                const ReadReceiver = ChildReceiver(false);
                const WriteReceiver = ChildReceiver(true);
                fn ChildReceiver(comptime writing: bool) type {
                    return struct {
                        op: *Op,
                        const Child = @This();
                        pub fn getEnv(self: Child) core.EnvOf(R) {
                            return self.op.receiver.getEnv();
                        }
                        pub fn setValue(self: Child, values: *const @Tuple(&.{usize})) void {
                            self.retire(.{ .value = values.* });
                        }
                        pub fn setError(self: Child, err: anyerror) void {
                            self.retire(.{ .err = err });
                        }
                        pub fn setStopped(self: Child) void {
                            self.retire(.stopped);
                        }
                        fn retire(self: Child, result: core.Completion(@Tuple(&.{usize}))) void {
                            self.op.pending_result = result;
                            core.cleanupOperation(if (writing) &self.op.child.write else &self.op.child.read, core.CleanupContinuation.init(self.op, onRetired));
                        }
                        fn onRetired(op: *Op) void {
                            switch (op.pending_result) {
                                .err => |err| op.receiver.setError(err),
                                .stopped => op.receiver.setStopped(),
                                .value => |v| {
                                    if (writing) {
                                        if (v[0] != op.chunk) return op.receiver.setError(error.ShortWrite);
                                        op.completed[0] += v[0];
                                        op.chunk = 0;
                                    } else {
                                        if (v[0] == 0) return op.receiver.setValue(&op.completed);
                                        if (v[0] > @min(op.sender.scratch.len, (op.sender.options.max_bytes orelse std.math.maxInt(u64)) - op.completed[0]))
                                            return op.receiver.setError(error.InvalidReadCount);
                                        op.chunk = v[0];
                                    }
                                    op.queue();
                                },
                            }
                        }
                    };
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn Copy(comptime Source: type, comptime Destination: type) type {
    return fluent.Sender(CopyImpl(Source, Destination));
}

pub fn copy(reader: anytype, writer: anytype, scratch: []u8, options: Options) Copy(@TypeOf(reader), @TypeOf(writer)) {
    return fluent.asSender(CopyImpl(@TypeOf(reader), @TypeOf(writer)){ .reader = reader, .writer = writer, .scratch = scratch, .options = options });
}
