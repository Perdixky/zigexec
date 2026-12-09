/// Intrusive job: owned by an operation, never allocated by queue submission.
pub const Task = struct {
    link: @import("std").SinglyLinkedList.Node = .{},
    run: *const fn (*Task) void,
};
