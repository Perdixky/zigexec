const linux = @import("std").os.linux;
const io = @import("../../io/request.zig");

pub fn decode(kind: io.Kind, result: i32) io.Result {
    if (result >= 0) return .{ .value = @intCast(result) };
    const err: linux.E = @fromBackingInt(@as(u16, @intCast(-result)));
    if (err == .CANCELED) return .stopped;
    if ((kind == .sleep or kind == .sleep_until) and err == .TIME) return .{ .value = 0 };
    return .{ .err = @import("../../os/linux.zig").failure(err) };
}
