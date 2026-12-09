//! Sequence senders follow the NVIDIA stdexec exec::subscribe / set_next protocol.
pub const Subscription = @import("protocol.zig").Subscription;
pub const subscribeInto = @import("protocol.zig").subscribeInto;
pub const Pull = @import("pull.zig").Pull;
pub const TransformEach = @import("transform_each.zig").TransformEach;
pub const transformEach = @import("transform_each.zig").transformEach;
pub const IgnoreAllValues = @import("ignore_all_values.zig").IgnoreAllValues;
pub const ignoreAllValues = @import("ignore_all_values.zig").ignoreAllValues;
