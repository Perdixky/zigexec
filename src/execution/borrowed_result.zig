//! Detect completion values that borrow operation storage and must be consumed
//! before operation cleanup completes.
const value_traits = @import("value_traits.zig");

pub const contains = value_traits.borrowsOperation;
