//! Checks for movable handles and address-sensitive objects.
const std = @import("std");

/// Empty handles are valid values, distinct from moved or released handles.
pub const MoveGuard = std.safety.ConfigurableState(
    enum { live, moved, released },
    .{ .stack_trace_frames = 0 },
    .{ .name = "handle" },
);

/// Like std.safety.Pinned, with synchronization for concurrent first use.
pub const SharedPin = std.safety.ConfigurableBoundTo(
    std.safety.addressOf,
    .{ .thread_safe = true },
    std.safety.pinned_messages,
);
