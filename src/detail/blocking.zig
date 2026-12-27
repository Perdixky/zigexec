//! Process-internal blocking synchronization wrappers around std.Io.
const std = @import("std");

pub const io = std.Io.Threaded.global_single_threaded.io();

pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }
    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(io);
    }
    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(io);
    }
};

pub const Condition = struct {
    inner: std.Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(io, &mutex.inner);
    }
    pub fn signal(self: *Condition) void {
        self.inner.signal(io);
    }
    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(io);
    }
};
