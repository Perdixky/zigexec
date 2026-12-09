//! Intrusive FIFO with constant-time append, pop, and batch transfer.
const List = @import("std").SinglyLinkedList;

pub fn Fifo(comptime T: type, comptime field: []const u8) type {
    return struct {
        list: List = .{},
        last: ?*List.Node = null,

        pub fn isEmpty(self: @This()) bool {
            return self.list.first == null;
        }

        pub fn append(self: *@This(), item: *T) void {
            const link: *List.Node = &@field(item, field);
            if (self.last) |last| last.insertAfter(link) else self.list.prepend(link);
            self.last = link;
        }

        pub fn prepend(self: *@This(), item: *T) void {
            const link: *List.Node = &@field(item, field);
            self.list.prepend(link);
            if (self.last == null) self.last = link;
        }

        pub fn pop(self: *@This()) ?*T {
            const link = self.list.popFirst() orelse return null;
            if (self.list.first == null) self.last = null;
            link.next = null;
            return @fieldParentPtr(field, link);
        }

        pub fn appendBatch(self: *@This(), batch: *@This()) void {
            const first = batch.list.first orelse return;
            if (self.last) |last| last.next = first else self.list = batch.list;
            self.last = batch.last;
            batch.* = .{};
        }
    };
}
