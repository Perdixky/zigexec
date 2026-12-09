const std = @import("std");
const ex = @import("../root.zig");
const os = @import("../os/linux.zig");
const linux = std.os.linux;
pub const ReadEnd = @import("../fs/root.zig").File;
pub const WriteEnd = ReadEnd;

pub const Options = struct { nonblocking: bool = false };

/// Initialize both independent owners at their final addresses.
pub fn open(context: anytype, reader: *ReadEnd(@TypeOf(context)), writer: *WriteEnd(@TypeOf(context)), options: Options) !void {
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
pub const Readable = ex.io.Readable;
pub const Writable = ex.io.Writable;
pub const Copy = ex.io.Copy;
pub const readable = ex.io.readable;
pub const writable = ex.io.writable;
pub const copy = ex.io.copy;
