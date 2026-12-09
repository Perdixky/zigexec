//! Intrusive, allocation-free cooperative cancellation primitives.
const std = @import("std");
const blocking = @import("../detail/blocking.zig");

const check_lifetime = std.debug.runtime_safety;

const Invocation = struct {
    thread: std.Thread.Id,
    removed: bool = false,
};

/// Intrusive, allocation-free stop source. Keep its address stable after use.
pub const StopSource = struct {
    requested: std.atomic.Value(bool) = .init(false),
    mutex: blocking.Mutex = .{},
    finished: blocking.Condition = .{},
    callbacks: std.DoublyLinkedList = .{},
    running: if (check_lifetime) usize else void = if (check_lifetime) 0 else {},
    registrations: if (check_lifetime) usize else void = if (check_lifetime) 0 else {},

    pub fn token(self: *StopSource) StopToken {
        return .{ .source = self };
    }

    /// The winning caller runs registered callbacks synchronously, outside the lock.
    /// Recursive requests return false. Callbacks may register/remove callbacks.
    /// Source lifetime must include the whole call, even if a callback completes work.
    pub fn requestStop(self: *StopSource) bool {
        if (self.requested.load(.acquire)) return false;
        self.mutex.lock();
        if (self.requested.swap(true, .acq_rel)) {
            self.mutex.unlock();
            return false;
        }
        while (self.callbacks.first) |link| {
            const callback: *StopCallback = @fieldParentPtr("link", link);
            self.unlinkLocked(callback);
            self.invokeLocked(callback);
        }
        self.mutex.unlock();
        return true;
    }

    /// Check that all registrations and dispatches have ended before destroying a source.
    pub fn deinit(self: *StopSource) void {
        if (!check_lifetime) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.callbacks.first == null and self.running == 0 and self.registrations == 0);
    }

    fn unlinkLocked(self: *StopSource, callback: *StopCallback) void {
        self.callbacks.remove(&callback.link);
        callback.link = .{};
        callback.linked = false;
    }

    fn invokeLocked(self: *StopSource, callback: *StopCallback) void {
        // Execution bookkeeping lives on the dispatcher's stack, so a callback may
        // unregister AND destroy its own registration while executing.
        var invocation: Invocation = .{ .thread = std.Thread.getCurrentId() };
        callback.invocation = &invocation;
        const function = callback.function;
        const context = callback.context;
        if (check_lifetime) self.running += 1;
        self.mutex.unlock();
        function(context);
        self.mutex.lock();
        if (!invocation.removed) callback.invocation = null;
        if (check_lifetime) self.running -= 1;
        self.finished.broadcast();
    }
};

/// A borrowed, nullable handle. The source must outlive tokens and registrations.
pub const StopToken = struct {
    source: ?*StopSource = null,

    pub fn stopRequested(self: StopToken) bool {
        return if (self.source) |source| source.requested.load(.acquire) else false;
    }

    pub fn stopPossible(self: StopToken) bool {
        return self.source != null;
    }
};

/// Register in place; never move/copy a registered callback. init may invoke
/// immediately. deinit waits for a foreign invocation, but supports self-removal.
pub const StopCallback = struct {
    source: ?*StopSource = null,
    context: *anyopaque = undefined,
    function: *const fn (*anyopaque) void = undefined,
    link: std.DoublyLinkedList.Node = .{},
    linked: bool = false,
    invocation: ?*Invocation = null,

    pub fn init(self: *StopCallback, token: StopToken, context: *anyopaque, function: *const fn (*anyopaque) void) void {
        std.debug.assert(self.source == null);
        self.* = .{ .source = token.source, .context = context, .function = function };
        const source = token.source orelse return;
        source.mutex.lock();
        if (check_lifetime) source.registrations += 1;
        if (source.requested.load(.acquire)) {
            source.invokeLocked(self);
        } else {
            source.callbacks.prepend(&self.link);
            self.linked = true;
        }
        source.mutex.unlock();
    }

    pub fn deinit(self: *StopCallback) void {
        const source = self.source orelse return;
        source.mutex.lock();
        defer source.mutex.unlock();
        if (self.linked) source.unlinkLocked(self);
        while (self.invocation) |invocation| {
            if (invocation.thread == std.Thread.getCurrentId()) {
                invocation.removed = true;
                break;
            }
            source.finished.wait(&source.mutex);
        }
        if (check_lifetime) source.registrations -= 1;
        self.source = null;
        self.invocation = null;
    }
};
