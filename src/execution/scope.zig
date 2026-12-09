//! Resource cleanup records, not execution reference counts. Producers must not
//! access operation storage after signaling completion. Only resource-owning
//! algorithms register here; ordinary I/O and scheduling incur no atomics.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");
pub const Scope = struct {
    pub const ReleaseAction = struct {
        context: ?*anyopaque = null,
        release_fn: ?*const fn (*anyopaque) void = null,
        pub fn run(self: @This()) void {
            if (self.release_fn) |function| function(self.context.?);
        }
    };
    pub const Retirement = struct {
        link: std.SinglyLinkedList.Node = .{},
        prepare: *const fn (*Retirement) ReleaseAction,
    };
    retirement_mutex: blocking.Mutex = .{},
    retirements: std.SinglyLinkedList = .{},
    pub fn onRetired(self: *Scope, record: *Retirement) void {
        self.retirement_mutex.lock();
        self.retirements.prepend(&record.link);
        self.retirement_mutex.unlock();
    }
    /// An operation being reconstructed takes back its own resource record.
    /// Other branches may still be registering or removing their records.
    pub fn remove(self: *Scope, record: *Retirement) void {
        self.retirement_mutex.lock();
        defer self.retirement_mutex.unlock();
        self.retirements.remove(&record.link);
        record.link = .{};
    }
    /// All producers have completed, so no registration can still be publishing.
    /// Plain roots may destroy this scope during continuation: detach records
    /// first, run continuation, then release associations from stack storage.
    pub fn complete(self: *Scope, continuation: anytype) void {
        const records = self.retirements.first;
        self.retirements = .{};
        releaseAfter(records, continuation);
    }
    /// Cleanup-driving roots call this after child cleanup has finished: release
    /// any remaining associations first, then tail-call continuation.
    pub fn releaseThen(self: *Scope, continuation: anytype) void {
        const records = self.retirements.first;
        self.retirements = .{};
        var current = records;
        while (current) |link| {
            current = link.next;
            link.* = .{};
            const record: *Retirement = @fieldParentPtr("link", link);
            record.prepare(record).run();
        }
        continuation.run();
    }
    fn releaseAfter(records: ?*std.SinglyLinkedList.Node, continuation: anytype) void {
        var actions: [32]ReleaseAction = undefined;
        var count: usize = 0;
        var current = records;
        while (current) |link| {
            current = link.next;
            link.* = .{};
            const record: *Retirement = @fieldParentPtr("link", link);
            actions[count] = record.prepare(record);
            count += 1;
            if (count == actions.len) break;
        }
        if (current != null) releaseAfter(current, continuation) else continuation.run();
        while (count > 0) {
            count -= 1;
            actions[count].run(); // Only stack-owned data; operation may already be gone.
        }
    }
};
