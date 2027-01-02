//! Stop tokens accepted by execution environments and callback registration.
const std = @import("std");
const stop = @import("../cancellation/stop.zig");
pub const StopToken = stop.StopToken;
pub const StopSource = stop.StopSource;
pub const StopCallback = stop.StopCallback;
pub const NeverStopToken = struct {
    pub fn stopRequested(_: @This()) bool {
        return false;
    }
    pub fn stopPossible(_: @This()) bool {
        return false;
    }
};

pub fn canonicalToken(token: anytype) if (@TypeOf(token) == NeverStopToken) NeverStopToken else StopToken {
    const T = @TypeOf(token);
    if (T == NeverStopToken or T == StopToken) return token;
    // Preserve the old typed-argument convenience for anonymous token literals.
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "source")) @compileError("zigexec: unknown stop token field: " ++ name);
    }
    return .{ .source = if (@hasField(T, "source")) token.source else null };
}
