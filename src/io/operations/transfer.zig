//! Fill or flush a borrowed byte slice using one short-transfer operation at a time.
//! Error and stopped completions can follow an already transferred prefix.
const std = @import("std");
const fluent = @import("../../execution/sender.zig");
const ScheduleTask = @import("../../detail/task.zig").Task;
const TrampolineScheduler = @import("../../schedulers/trampoline.zig").TrampolineScheduler;
const operation_contract = @import("../../protocol/operation.zig");
const receiver_contract = @import("../../protocol/receiver.zig");
const receivers = @import("../../execution/receiver.zig");
const io = @import("../root.zig");

pub const Mode = enum { read, write, recv, send };

pub fn Transfer(comptime Context: type, comptime mode: Mode) type {
    const reading = mode == .read or mode == .recv;
    const file = mode == .read or mode == .write;
    const Leaf = switch (mode) {
        .read => io.ReadSome(Context),
        .write => io.WriteSome(Context),
        .recv => io.Recv(Context),
        .send => io.Send(Context),
    };
    return struct {
        context: Context,
        fd: io.Handle,
        buffer: if (reading) []u8 else []const u8,
        offset: if (file) u64 else void = if (file) io.current_offset else {},
        flags: if (mode == .send) u32 else void = if (mode == .send) 0 else {},
        pub const Values = @Tuple(&.{usize});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: receivers.Receiver(Values, R),
                output: Values = .{0},
                child: operation_contract.ChildOf(Leaf, *Op) = undefined,
                resume_task: ScheduleTask = .{ .run = resumeTransfer },
                const Op = @This();
                comptime {
                    std.safety.assert(!operation_contract.hasDeinit(@FieldType(Op, "child")));
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn reset(self: *Op) void {
                    self.output = .{0};
                }

                pub fn start(self: *Op) void {
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const s = self.sender;
                    if (s.buffer.len == 0) return self.receiver.setValue(self.output);
                    // Linux file positions are signed. Reserve the all-ones value for
                    // current_offset and validate the last byte before the first write.
                    if (file and s.offset != io.current_offset) {
                        const max = std.math.maxInt(i64);
                        if (s.offset > max or s.buffer.len - 1 > max - s.offset)
                            return self.receiver.setValue(error.InvalidOffset);
                    }
                    self.issue();
                }
                fn issue(self: *Op) void {
                    const s = self.sender;
                    const progress = self.output[0];
                    const rest = s.buffer[progress..];
                    const part = rest[0..@min(rest.len, std.math.maxInt(u32))];
                    const offset = if (file and s.offset != io.current_offset) s.offset + progress else io.current_offset;
                    const next = switch (mode) {
                        .read => io.readSome(s.context, s.fd, part, offset),
                        .write => io.writeSome(s.context, s.fd, part, offset),
                        .recv => io.recv(s.context, s.fd, part, 0),
                        .send => io.send(s.context, s.fd, part, s.flags),
                    };
                    receivers.connectChild(&self.child, next, self);
                    self.child.start();
                }
                fn resumeTransfer(task: *ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("resume_task", task);
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    self.issue();
                }
                pub fn setValue(self: *Op, result: anyerror!Values) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    const count = values[0];
                    if (count == 0) return self.receiver.setValue(if (reading) error.UnexpectedEof else error.WriteZero);
                    std.safety.assert(count <= self.sender.buffer.len - self.output[0]);
                    self.output[0] += count;
                    if (self.output[0] == self.sender.buffer.len) return self.receiver.setValue(self.output);
                    (TrampolineScheduler{}).submit(&self.resume_task);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn readExact(context: anytype, fd: io.Handle, buffer: []u8, offset: u64) io.ReadExact(@TypeOf(context)) {
    return fluent.asSender(Transfer(@TypeOf(context), .read){ .context = context, .fd = fd, .buffer = buffer, .offset = offset });
}
pub fn writeAll(context: anytype, fd: io.Handle, buffer: []const u8, offset: u64) io.WriteAll(@TypeOf(context)) {
    return fluent.asSender(Transfer(@TypeOf(context), .write){ .context = context, .fd = fd, .buffer = buffer, .offset = offset });
}
/// Fill the slice from a connected byte stream. Zero bytes before it is full means EOF.
pub fn recvExact(context: anytype, fd: io.Handle, buffer: []u8) io.RecvExact(@TypeOf(context)) {
    return fluent.asSender(Transfer(@TypeOf(context), .recv){ .context = context, .fd = fd, .buffer = buffer });
}
pub fn sendAll(context: anytype, fd: io.Handle, buffer: []const u8, flags: u32) io.SendAll(@TypeOf(context)) {
    return fluent.asSender(Transfer(@TypeOf(context), .send){ .context = context, .fd = fd, .buffer = buffer, .flags = flags });
}
