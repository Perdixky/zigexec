//! Intrusive, allocation-free cooperative cancellation primitives.
const std = @import("std");
const Slot = @import("slot.zig").Slot;
const blocking = @import("../detail/blocking.zig");

const check_lifetime = @import("builtin").optimize.runtimeSafety();

const Invocation = struct {
    thread: std.Thread.Id,
    removed: bool = false,
};

/// Intrusive, allocation-free stop source. Keep its address stable after use.
pub const StopSource = struct {
    signal: @import("reactor.zig").Signal = .{},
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
        if (self.signal.requested()) return false;
        self.mutex.lock();
        if (!self.signal.request()) {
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
        std.safety.assert(self.callbacks.first == null and self.running == 0 and self.registrations == 0);
    }

    fn unlinkLocked(self: *StopSource, callback: *StopCallback) void {
        self.callbacks.remove(&callback.link);
        callback.link = .{};
    }

    fn invokeLocked(self: *StopSource, callback: *StopCallback) void {
        // Execution bookkeeping lives on the dispatcher's stack, so a callback may
        // unregister AND destroy its own registration while executing.
        var invocation: Invocation = .{ .thread = std.Thread.getCurrentId() };
        const target = callback.state.registered;
        callback.state = .{ .invoking = &invocation };
        if (check_lifetime) self.running += 1;
        self.mutex.unlock();
        target.function(target.context);
        self.mutex.lock();
        if (!invocation.removed) callback.state = .idle;
        if (check_lifetime) self.running -= 1;
        self.finished.broadcast();
    }
};

/// A borrowed, nullable handle. The source must outlive tokens and registrations.
pub const StopToken = struct {
    source: ?*StopSource = null,

    pub fn stopRequested(self: StopToken) bool {
        return if (self.source) |source| source.signal.requested() else false;
    }

    pub fn stopPossible(self: StopToken) bool {
        return self.source != null;
    }
};

/// Register in place; never move/copy a registered callback. init may invoke
/// immediately. deinit waits for a foreign invocation, but supports self-removal.
pub const StopCallback = struct {
    // The source stores a pointer to our intrusive link until deinit.
    pinned: std.safety.Pinned = .unbound,
    source: ?*StopSource = null,
    link: std.DoublyLinkedList.Node = .{},
    // Only a direct registration has a non-null source. Its state is
    // protected by that source's mutex. A slot owns its own synchronization.
    state: union(enum) {
        idle,
        registered: struct { context: *anyopaque, function: *const fn (*anyopaque) void },
        invoking: *Invocation,
        shared: *Slot,
    } = .idle,

    /// Bind in the current cancellation domain. A stopped slot lets the
    /// caller skip submission or forward stop directly to a private source.
    pub fn initIn(self: *StopCallback, env: anytype, context: *anyopaque, function: *const fn (*anyopaque) void) bool {
        const token = env.stop_token;
        if (comptime @TypeOf(token) == @import("../protocol/stop_token.zig").NeverStopToken) return true;
        if (!token.stopPossible()) return true;
        if (@hasField(@TypeOf(env), "cancel_slot")) {
            if (env.cancel_slot) |slot| {
                std.safety.assert(self.source == null and self.state == .idle);
                self.pinned.bind();
                self.state = .{ .shared = slot };
                switch (slot.install(token, context, function)) {
                    .installed => return true,
                    .busy => {
                        self.pinned.unbind();
                        self.state = .idle;
                    },
                    .stopped => {
                        self.pinned.unbind();
                        self.state = .idle;
                        return false;
                    },
                }
            }
        }
        self.init(token, context, function);
        return true;
    }

    pub fn init(self: *StopCallback, token: StopToken, context: *anyopaque, function: *const fn (*anyopaque) void) void {
        std.safety.assert(self.source == null and self.state == .idle);
        const source = token.source orelse return;
        self.pinned.bind();
        self.source = source;
        self.state = .{ .registered = .{ .context = context, .function = function } };
        source.mutex.lock();
        if (check_lifetime) source.registrations += 1;
        if (source.signal.requested()) {
            source.invokeLocked(self);
        } else {
            source.callbacks.prepend(&self.link);
        }
        source.mutex.unlock();
    }

    pub fn deinit(self: *StopCallback) void {
        self.pinned.assertUnchangedOrUnbound();
        const source = self.source orelse {
            if (self.state == .shared) {
                self.state.shared.clear();
                self.pinned.unbind();
                self.state = .idle;
            }
            return;
        };
        source.mutex.lock();
        defer source.mutex.unlock();
        if (self.state == .registered) source.unlinkLocked(self);
        while (self.state == .invoking) {
            const invocation = self.state.invoking;
            if (invocation.thread == std.Thread.getCurrentId()) {
                invocation.removed = true;
                break;
            }
            source.finished.wait(&source.mutex);
        }
        if (check_lifetime) source.registrations -= 1;
        self.pinned.unbind();
        self.source = null;
        self.state = .idle;
    }
};
