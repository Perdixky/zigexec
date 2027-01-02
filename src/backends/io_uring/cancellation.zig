//! Reactor-only watches borrow tokens until request completion. No pointer
//! to a request, a callback or a source crosses threads in a wakeup.
const std = @import("std");
const stop = @import("../../cancellation/stop.zig");
const Notifier = @import("../../cancellation/reactor.zig").Notifier;
const Context = @import("context.zig");
const Request = @import("request.zig");

pub const Watches = struct {
    notifier: Notifier = .{ .wake = wake },
    active: std.DoublyLinkedList = .{},

    fn wake(notifier: *Notifier) void {
        const self: *Watches = @fieldParentPtr("notifier", notifier);
        const ctx: *Context = @fieldParentPtr("watches", self);
        ctx.notifyStop();
    }

    pub fn canWatchBoth(self: *Watches, parent: stop.StopToken, owner: stop.StopToken) bool {
        return parent.source.?.signal.watch(&self.notifier) == .watching and
            owner.source.?.signal.watch(&self.notifier) == .watching;
    }

    pub fn check(self: *Watches, ctx: *Context) void {
        std.safety.assert(ctx.isReactorThread());
        var cursor = self.active.first;
        while (cursor) |link| : (cursor = link.next) {
            const watch: *Watch = @fieldParentPtr("link", link);
            // cancel only queues work. It never delivers completion here.
            if (watch.token.stopRequested() or watch.owner.stopRequested()) ctx.cancel(watch.request);
        }
    }
};

const Watch = struct {
    link: std.DoublyLinkedList.Node = .{},
    token: stop.StopToken,
    owner: stop.StopToken,
    request: *Request,

    fn trackLifetime(self: *const Watch, add: bool) void {
        if (comptime !@import("builtin").optimize.runtimeSafety()) return;
        for ([_]stop.StopToken{ self.token, self.owner }) |token| {
            const source = token.source orelse continue;
            source.mutex.lock();
            defer source.mutex.unlock();
            if (add) source.registrations += 1 else source.registrations -= 1;
        }
    }
};

/// Request.cancellable doubles as the tag. Only a direct callback can
/// cancel from another thread. A null local watch means no stop token.
pub const Registration = union {
    local: ?Watch,
    direct: stop.StopCallback,

    pub fn bind(self: *Registration, ctx: *Context, request: *Request, env: anytype, ptr: *anyopaque, cancel: *const fn (*anyopaque) void) bool {
        std.safety.assert(!request.cancellable);
        const source = env.stop_token.source orelse {
            self.* = .{ .local = null };
            return true;
        };
        const owner = @import("../../io/resource/guard.zig").ownerStop(env);
        if (owner.stopPossible()) {
            // The guard already bound both sources to this reactor. Neither
            // can migrate before we drop the resource borrow.
            std.safety.assert(ctx.isReactorThread());
            if (env.stop_token.stopRequested() or owner.stopRequested()) return false;
            self.attach(ctx, request, env.stop_token, owner);
            return true;
        }
        if (ctx.isReactorThread()) {
            switch (source.signal.watch(&ctx.watches.notifier)) {
                .watching => {
                    self.attach(ctx, request, env.stop_token, .{});
                    return true;
                },
                .stopped => return false,
                .fallback => {},
            }
        }
        // A remote submission can be rejected inline. A second reactor
        // sharing this source also needs its own independent subscription.
        request.cancellable = true;
        self.* = .{ .direct = .{} };
        return self.direct.initIn(env, ptr, cancel);
    }

    fn attach(self: *Registration, ctx: *Context, request: *Request, token: stop.StopToken, owner: stop.StopToken) void {
        self.* = .{ .local = .{ .token = token, .owner = owner, .request = request } };
        const watch = &self.local.?;
        watch.trackLifetime(true);
        ctx.watches.active.prepend(&watch.link);
    }

    pub fn detach(self: *Registration, ctx: *Context, request: *const Request) void {
        if (request.cancellable) return self.direct.deinit();
        const watch = if (self.local) |*w| w else return;
        std.safety.assert(ctx.isReactorThread());
        ctx.watches.active.remove(&watch.link);
        watch.trackLifetime(false);
    }
};
