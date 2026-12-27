//! Operation-owned POSIX pipes and explicit external-owner escape hatch.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const core = @import("../execution/protocol.zig");
const os = @import("../os/linux.zig");
const linux = std.os.linux;
const FileView = @import("../fs/root.zig").FileView;
const Empty = @Tuple(&.{});

pub const ReadEnd = @import("../fs/root.zig").File;
pub const WriteEnd = ReadEnd;
pub const ReadView = FileView;

pub const Options = struct { nonblocking: bool = false };

/// Borrowed write end of a pipe. Supports explicit early close to signal EOF
/// to the peer while the enclosing operation remains alive.
pub fn WriteView(comptime C: type) type {
    return struct {
        pub const borrowed_result = true;
        file: FileView(C),
        owner: *WriteEnd(C),
        const Self = @This();

        pub const WriteSome = FileView(C).WriteSome;
        pub const WriteAll = FileView(C).WriteAll;
        pub const Writable = FileView(C).Writable;
        pub const Close = WriteEnd(C).Close;

        pub fn writeSome(self: Self, data: []const u8) WriteSome {
            return self.file.writeSome(data);
        }
        pub fn writeAll(self: Self, data: []const u8) WriteAll {
            return self.file.writeAll(data);
        }
        pub fn writable(self: Self) Self.Writable {
            return self.file.writable();
        }
        pub fn close(self: Self) Close {
            return self.owner.close();
        }
    };
}

pub fn Open(comptime C: type) type {
    return fluent.Sender(OpenImpl(C));
}

/// Resource-owning sender yielding `(ReadView(C), WriteView(C))`. Both ends
/// are asynchronously closed during cleanup (idempotent if closed early).
pub fn open(context: anytype, options: Options) Open(@TypeOf(context)) {
    return fluent.asSender(OpenImpl(@TypeOf(context)){ .context = context, .options = options });
}

fn OpenImpl(comptime C: type) type {
    return struct {
        context: C,
        options: Options,
        pub const Values = @Tuple(&.{ ReadView(C), WriteView(C) });
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                reader: ReadEnd(C) = .{},
                writer: WriteEnd(C) = .{},
                close_op: core.OperationOf(ReadEnd(C).Close, CloseReceiver) = undefined,
                close_after: core.CleanupContinuation = .noop,
                close_stage: enum(u8) { idle, writer, reader } = .idle,
                opened: bool = false,
                receiver: core.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    var fds: [2]i32 = undefined;
                    _ = os.checked(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = self.sender.options.nonblocking })) catch |err| {
                        return self.receiver.setValue(err);
                    };
                    self.reader.adopt(self.sender.context, fds[0]);
                    self.writer.adopt(self.sender.context, fds[1]);
                    self.opened = true;
                    self.output = .{
                        self.reader.view(),
                        .{ .file = self.writer.view(), .owner = &self.writer },
                    };
                    self.receiver.setValue(&self.output);
                }
                // Reset closes both ends before the next start creates a new pair.
                pub const reset = deinitAsync;
                pub fn deinitAsync(self: *Op, continuation: anytype) void {
                    if (!self.opened) return continuation.run();
                    self.opened = false;
                    self.close_after = core.CleanupContinuation.fromValue(continuation);
                    self.close_stage = .writer;
                    core.connectChild(&self.close_op, self.writer.close(), CloseReceiver{ .op = self });
                    self.close_op.start();
                }
                const CloseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(_: @This()) core.UnstoppableEnv {
                        return .{};
                    }
                    pub fn setValue(self: @This(), _: anyerror!*const Empty) void {
                        self.advance();
                    }
                    pub fn setStopped(_: @This()) void {
                        unreachable;
                    }
                    fn advance(self: @This()) void {
                        const op = self.op;
                        if (op.close_stage == .writer) {
                            op.close_stage = .reader;
                            core.connectChild(&op.close_op, op.reader.close(), CloseReceiver{ .op = op });
                            return op.close_op.start();
                        }
                        op.close_stage = .idle;
                        const after = op.close_after;
                        after.run();
                    }
                };
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

/// Escape hatch: initialize both independent owners at caller-managed stable addresses.
pub fn openInto(context: anytype, reader: *ReadEnd(@TypeOf(context)), writer: *WriteEnd(@TypeOf(context)), options: Options) !void {
    if (reader == writer) return error.InvalidPipeEnds;
    if (!reader.tryReserve()) return error.ResourceBusy;
    errdefer reader.cancelReserve();
    if (!writer.tryReserve()) return error.ResourceBusy;
    errdefer writer.cancelReserve();
    var fds: [2]i32 = undefined;
    _ = try os.checked(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = options.nonblocking }));
    reader.commitAdopt(context, fds[0]);
    writer.commitAdopt(context, fds[1]);
}

pub const Readable = @import("readiness.zig").Readable;
pub const Writable = @import("readiness.zig").Writable;
pub const Copy = @import("copy.zig").Copy;
pub const readable = @import("readiness.zig").readable;
pub const writable = @import("readiness.zig").writable;
pub const copy = @import("copy.zig").copy;
