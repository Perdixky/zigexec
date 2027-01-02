//! Stable fd control block, async drain-and-close, and generic Owner slot.
const std = @import("std");
const blocking = @import("../../detail/blocking.zig");
const operation_contract = @import("../../protocol/operation.zig");
const receiver_contract = @import("../../protocol/receiver.zig");
const tokens = @import("../../protocol/stop_token.zig");
const receivers = @import("../../execution/receiver.zig");
const environment = @import("../../protocol/environment.zig");
const fluent = @import("../../execution/sender.zig");
const io = @import("../root.zig");
const os = @import("../../os/linux.zig");
const Empty = @Tuple(&.{});

pub const Control = struct {
    pub const State = enum(u8) { vacant, reserved, open };

    pinned: @import("../../detail/move_guard.zig").SharedPin = .unbound,
    mutex: blocking.Mutex = .{},
    stop: tokens.StopSource = .{},
    refs: std.atomic.Value(usize) = .init(closed),
    state: State = .vacant,
    fd: i32 = -1,
    waiter: ?Waiter = null,

    const Waiter = struct { ptr: *anyopaque, complete: *const fn (*anyopaque, i32) void };
    // One reference belongs to the open owner. Closing blocks admission and
    // holds that reference through requestStop, which can synchronously drop borrows.
    const closed: usize = 1 << (@bitSizeOf(usize) - 1);

    pub fn acquire(self: *Control) bool {
        self.pinned.assertUnchangedOrUnbound();
        var refs = self.refs.load(.monotonic);
        while (refs & closed == 0) {
            refs = self.refs.cmpxchgWeak(refs, refs + 1, .acquire, .monotonic) orelse return true;
        }
        return false;
    }

    pub fn drop(self: *Control) void {
        if (self.refs.fetchSub(1, .acq_rel) != closed + 1) return;
        // Finish StopSource lifetime verification BEFORE clearing state/fd and
        // releasing mutex, so concurrent reuse cannot race with stop.deinit().
        self.stop.deinit();
        self.mutex.lock();
        const waiter = self.waiter.?;
        const fd = self.fd;
        self.waiter = null;
        self.fd = -1;
        self.state = .vacant;
        self.mutex.unlock();
        waiter.complete(waiter.ptr, fd);
    }

    fn beginClose(self: *Control, waiter: Waiter) bool {
        self.mutex.lock();
        if (self.refs.fetchOr(closed, .acq_rel) & closed != 0) {
            self.mutex.unlock();
            return false;
        }
        self.waiter = waiter;
        self.mutex.unlock();
        _ = self.stop.requestStop();
        self.drop();
        return true;
    }
};

fn CloseImpl(comptime Context: type) type {
    return struct {
        context: ?Context,
        control: *Control,
        pub const Values = Empty;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                context: ?Context,
                control: *Control,
                receiver: receivers.Receiver(Empty, R),
                child: operation_contract.ChildOf(io.Close(Context), *Op) = undefined,
                fd: i32 = -1,
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.context == null or !self.control.beginClose(.{ .ptr = self, .complete = drained }))
                        self.receiver.setValue(error.ResourceClosed);
                }
                fn drained(ptr: *anyopaque, fd: i32) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    self.fd = fd;
                    receivers.connectChild(&self.child, io.close(self.context.?, fd), self);
                    self.child.start();
                }
                pub fn getEnv(self: *Op) environment.WithToken(receiver_contract.EnvOf(R), tokens.NeverStopToken) {
                    return self.receiver.getEnv().withStopToken(tokens.NeverStopToken{});
                }
                pub fn setValue(self: *Op, result: anyerror!Empty) void {
                    _ = result catch |err| {
                        // A closed context rejected the request before submitting it.
                        // All other close errors may follow descriptor disposal.
                        if (err == error.ContextClosed) return self.closeDirect();
                        self.receiver.setValue(err);
                        return;
                    };
                    self.receiver.setValue(.{});
                }
                pub fn setStopped(self: *Op) void {
                    self.closeDirect();
                }
                fn closeDirect(self: *Op) void {
                    os.close(self.fd) catch |err| return self.receiver.setValue(err);
                    self.receiver.setValue(.{});
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .context = self.context, .control = self.control, .receiver = .init(receiver) };
        }
    };
}

/// Initialize only at a stable address. Views and requests must retire before
/// the owner storage can be reused or destroyed.
pub fn Owner(comptime View: type, comptime Context: type) type {
    return struct {
        control: Control = .{},
        context: ?Context = null,
        const Self = @This();
        pub const Close = fluent.Sender(CloseImpl(Context));

        pub fn tryReserve(self: *Self) bool {
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            if (self.control.state != .vacant or self.control.refs.load(.acquire) != Control.closed) return false;
            self.control.pinned.bindOrAssertUnchanged();
            self.control.state = .reserved;
            return true;
        }
        pub fn cancelReserve(self: *Self) void {
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            std.safety.assert(self.control.state == .reserved);
            self.control.state = .vacant;
        }
        pub fn commitAdopt(self: *Self, context: Context, fd: i32) void {
            self.adoptFrom(.reserved, context, fd);
        }
        pub fn adopt(self: *Self, context: Context, fd: i32) void {
            self.adoptFrom(.vacant, context, fd);
        }
        fn adoptFrom(self: *Self, comptime expected: Control.State, context: Context, fd: i32) void {
            std.safety.assert(fd >= 0);
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            std.safety.assert(self.control.state == expected and self.control.refs.load(.acquire) == Control.closed);
            self.control.pinned.bindOrAssertUnchanged();
            self.context = context;
            self.control.stop = .{};
            self.control.waiter = null;
            self.control.fd = fd;
            self.control.state = .open;
            self.control.refs.store(1, .release);
        }
        pub fn isVacant(self: *Self) bool {
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            return self.control.state == .vacant and self.control.refs.load(.acquire) == Control.closed;
        }
        pub fn getContext(self: *const Self) Context {
            return self.context.?;
        }
        pub fn view(self: *Self) View {
            self.control.pinned.assertUnchangedOrUnbound();
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            return .{ .context = self.context orelse undefined, .fd = self.control.fd, .control = &self.control };
        }
        pub fn release(self: *Self) !i32 {
            self.control.pinned.assertUnchangedOrUnbound();
            const ctl = &self.control;
            ctl.mutex.lock();
            defer ctl.mutex.unlock();
            if (ctl.refs.cmpxchgStrong(1, Control.closed, .acq_rel, .monotonic)) |refs| {
                return if (refs & Control.closed != 0) error.ResourceClosed else error.ResourceBusy;
            }
            const fd = ctl.fd;
            ctl.stop.deinit();
            ctl.fd = -1;
            ctl.state = .vacant;
            self.context = null;
            return fd;
        }
        /// Dispose of a detached, idle owner without scheduling a close.
        pub fn discard(self: *Self) void {
            const fd = self.release() catch |err| switch (err) {
                error.ResourceClosed => return,
                else => @panic("zigexec: drain active work before destroying the handle"),
            };
            os.close(fd) catch {};
        }
        /// Close cancels outstanding operations. The sender retires once all
        /// borrowed operations and their cleanup have finished.
        pub fn close(self: *Self) Close {
            self.control.pinned.assertUnchangedOrUnbound();
            self.control.mutex.lock();
            const context = self.context;
            self.control.mutex.unlock();
            return fluent.asSender(CloseImpl(Context){ .context = context, .control = &self.control });
        }
    };
}
