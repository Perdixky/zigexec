//! POSIX pipes with movable handles or explicit external owners.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const receivers = @import("../execution/receiver.zig");
const os = @import("../os/linux.zig");
const linux = std.os.linux;
const FileView = @import("../fs/root.zig").FileView;
const Handle = @import("resource.zig").Handle;

pub const ReadEnd = @import("../fs/root.zig").File;
pub const WriteEnd = ReadEnd;
pub const ReadView = FileView;

pub const Options = struct { nonblocking: bool = false };

/// Borrowed write end of a pipe. Supports explicit early close to signal EOF
/// to the peer while the enclosing operation remains alive.
pub fn WriteView(comptime C: type) type {
    return struct {
        file: FileView(C),
        owner: *WriteEnd(C),
        const Self = @This();

        pub const WriteSome = FileView(C).WriteSome;
        pub const WriteAll = FileView(C).WriteAll;
        pub const Writable = FileView(C).Writable;
        pub const Close = WriteEnd(C).Close;

        pub fn fromOwner(owner: *WriteEnd(C)) Self {
            return .{ .file = owner.view(), .owner = owner };
        }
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

/// Transfer one independently owned handle per end.
pub fn open(context: anytype, options: Options) Open(@TypeOf(context)) {
    return fluent.asSender(OpenImpl(@TypeOf(context)){ .context = context, .options = options });
}

fn OpenImpl(comptime C: type) type {
    return struct {
        context: C,
        options: Options,
        const Reader = Handle(ReadEnd(C), ReadView(C));
        const Writer = Handle(WriteEnd(C), WriteView(C));
        pub const Values = @Tuple(&.{ Reader, Writer });
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: receivers.Receiver(Values, R),
                const Op = @This();

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    self.receiver.setValue(self.acquire());
                }
                fn acquire(self: *Op) !Values {
                    const allocator = try self.getEnv().getAllocator();
                    var reader = try Reader.init(allocator);
                    errdefer reader.deinit();
                    var writer = try Writer.init(allocator);
                    errdefer writer.deinit();
                    try openInto(self.sender.context, reader.ptr.?, writer.ptr.?, self.sender.options);
                    return .{ reader, writer };
                }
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
