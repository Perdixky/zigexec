//! Stable fd ownership, cancellation of outstanding borrows, and scoped use.
const control = @import("resource/control.zig");
const guard_mod = @import("resource/guard.zig");
const scoped_mod = @import("resource/scoped.zig");

pub const Control = control.Control;
pub const Owner = control.Owner;
pub const Guard = guard_mod.Guard;
pub const guard = guard_mod.guard;
pub const Acquired = scoped_mod.Acquired;
pub const Ticket = scoped_mod.Ticket;
pub const Expose = scoped_mod.Expose;
pub const expose = scoped_mod.expose;
pub const Scoped = scoped_mod.Scoped;
pub const scoped = scoped_mod.scoped;
