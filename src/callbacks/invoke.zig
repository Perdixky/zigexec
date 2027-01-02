const callable = @import("../protocol/callback.zig");

pub fn invokeStored(callback: anytype, args: anytype) callable.InvokeResult(@typeInfo(@TypeOf(callback)).pointer.child, @TypeOf(args)) {
    const F = @typeInfo(@TypeOf(callback)).pointer.child;
    if (@typeInfo(F) == .@"struct") {
        if (comptime callable.isFunctionAdapter(F)) {
            return @call(.auto, F.callTuple, .{ callback.*, args });
        }
        const receiver = if (comptime callable.SelfArgument(F, "call") == F) callback.* else callback;
        return @call(.auto, F.call, .{receiver} ++ args);
    }
    return @call(.auto, callback.*, args);
}

pub fn resultValues(value: anytype) callable.ReturnedValues(@TypeOf(value)) {
    return if (@TypeOf(value) == void) .{} else .{value};
}
