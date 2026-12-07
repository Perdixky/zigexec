const ex = @import("../../root.zig");

pub fn SendAll(comptime Context: type) type {
    return @import("transfer.zig").Transfer(Context, .send);
}

pub fn sendAll(context: anytype, fd: i32, buffer: []const u8, flags: u32) ex.Sender(SendAll(@TypeOf(context))) {
    return ex.asSender(SendAll(@TypeOf(context)){ .context = context, .fd = fd, .buffer = buffer, .flags = flags });
}
