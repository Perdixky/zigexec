const std = @import("std");
const io = @import("../../io/request.zig");
const Request = @This();

/// A stop callback can race with submit or reach cancel first.
pinned: @import("../../detail/move_guard.zig").SharedPin = .unbound,
description: io.Description,
/// Optional Linux buffer selection for a recv with an empty caller buffer.
selection: ?*const BufferSelection = null,
context: *anyopaque,
complete: *const fn (*anyopaque, io.Result) void,
/// Set by the submitter when a stop callback may call cancel().
cancellable: bool = false,
cancel_state: std.atomic.Value(u8) = .init(@backingInt(CancelState.idle)),
queue_link: std.SinglyLinkedList.Node = .{},
cancel_link: std.DoublyLinkedList.Node = .{},
// Protected by Context.mutex (only touched when canceled from another thread).
cancel_queued: bool = false,
// Reactor-owned state; never accessed by submitting or canceling threads.
in_flight: bool = false,
local_cancel_queued: bool = false,
cancel_sent: bool = false,
cancel_pending: bool = false,
/// The target CQE arrived while its cancellation CQE is still outstanding.
parked: bool = false,
scratch: Scratch = undefined,

pub const CancelState = enum(u8) { idle = 0, canceling = 1, done = 2 };

/// Storage with disjoint lifetimes. The kernel copies a sleep's timespec while
/// preparing the SQE inside io_uring_enter, before any CQE for it can exist; a
/// raw CQE result is parked only after that, while waiting for the cancel CQE.
pub const Scratch = extern union {
    timeout: std.os.linux.kernel_timespec,
    res: i32,
};

pub fn finish(self: *Request, result: io.Result) void {
    self.pinned.assertUnchanged();
    const complete = self.complete;
    const context = self.context;
    complete(context, result);
}

/// The group must outlive the receive. Each selected ID is transferred once,
/// including a zero-length selection. on_buffer runs on the reactor before
/// the terminal completion, and may submit work or request cancellation.
/// Use a non-incremental group without bundling: each CQE transfers one whole buffer.
/// Only finish releases the Request. The consumer returns IDs to its group.
pub const BufferSelection = struct {
    group: u16,
    multishot: bool,
    on_buffer: *const fn (*anyopaque, u16, usize) void,
};
