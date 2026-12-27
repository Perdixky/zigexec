//! A stop source may outlive the reactor that first observed it. Remember a
//! weak numeric ID so that a late stop never dereferences a retired reactor.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");

pub const Notifier = struct {
    id: u32 = 0,
    link: std.DoublyLinkedList.Node = .{},
    wake: *const fn (*Notifier) void,

    var mutex: blocking.Mutex = .{};
    var live: std.DoublyLinkedList = .{};
    var next_id: u32 = 2; // 0 and 1 are reserved for Signal.

    pub fn register(self: *Notifier) void {
        mutex.lock();
        defer mutex.unlock();
        // Never recycle IDs. On exhaustion new reactors use callbacks.
        if (next_id == 0) return;
        self.id = next_id;
        next_id +%= 1;
        live.prepend(&self.link);
    }

    pub fn unregister(self: *Notifier) void {
        if (self.id == 0) return;
        mutex.lock();
        defer mutex.unlock();
        live.remove(&self.link);
    }

    // Only called on a stop edge. Never run user code under this lock.
    fn notify(id: u32) void {
        mutex.lock();
        defer mutex.unlock();
        var cursor = live.first;
        while (cursor) |link| : (cursor = link.next) {
            const self: *Notifier = @fieldParentPtr("link", link);
            if (self.id == id) return self.wake(self);
        }
    }
};

/// A single publication race per source. Stop wins before the first watch,
/// or sees the published reactor and wakes it. Later watches only load.
pub const Signal = struct {
    const idle = 0;
    const stopped = 1;
    state: std.atomic.Value(u32) = .init(idle),

    pub fn requested(self: *const Signal) bool {
        return self.state.load(.acquire) == stopped;
    }

    pub fn watch(self: *Signal, reactor: *Notifier) enum { watching, stopped, fallback } {
        const key = reactor.id;
        if (key == 0) return .fallback;
        var state = self.state.load(.acquire);
        if (state == idle) state = self.state.cmpxchgStrong(idle, key, .acq_rel, .acquire) orelse key;
        if (state == key) return .watching;
        return if (state == stopped) .stopped else .fallback;
    }

    pub fn request(self: *Signal) bool {
        const previous = self.state.swap(stopped, .acq_rel);
        if (previous == stopped) return false;
        if (previous != idle) Notifier.notify(previous);
        return true;
    }
};
