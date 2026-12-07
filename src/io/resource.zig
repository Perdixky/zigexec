//! Stable fd ownership, cancellation of outstanding borrows, and scoped use.
const std = @import("std");
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const callable = @import("../detail/callable.zig");
const Mutex = @import("../detail/sync.zig").Mutex;
const retain = @import("../detail/lifetime.zig").retainUnlessDone;
const os = @import("linux.zig");

pub const Control = struct {
    mutex: Mutex = .{},
    stop: ex.StopSource = .{},
    refs: std.atomic.Value(usize) = .init(closed),
    fd: i32 = -1,
    waiter: ?Waiter = null,

    const Waiter = struct { ptr: *anyopaque, complete: *const fn (*anyopaque, i32) void };
    // One reference belongs to the open owner. Closing blocks admission and
    // holds that reference through requestStop, which can synchronously drop borrows.
    const closed: usize = 1 << (@bitSizeOf(usize) - 1);

    pub fn acquire(self: *Control) bool {
        var refs = self.refs.load(.monotonic);
        while (refs & closed == 0) {
            refs = self.refs.cmpxchgWeak(refs, refs + 1, .acquire, .monotonic) orelse return true;
        }
        return false;
    }

    pub fn drop(self: *Control) void {
        if (self.refs.fetchSub(1, .acq_rel) != closed + 1) return;
        self.mutex.lock();
        const waiter = self.waiter.?;
        const fd = self.fd;
        self.waiter = null;
        self.fd = -1;
        self.mutex.unlock();
        self.stop.deinit();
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
        context: Context,
        control: *Control,
        pub const Values = ex.Values(.{});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                context: Context,
                control: *Control,
                receiver: ex.TypedReceiver(Values, R),
                child: ex.meta.OperationOf(ex.io.Close(Context), *Op) = undefined,
                fd: i32 = -1,
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (!self.control.beginClose(.{ .ptr = self, .complete = drained }))
                        self.receiver.setError(error.ResourceClosed);
                }
                fn drained(ptr: *anyopaque, fd: i32) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    self.fd = fd;
                    core.connectChild(&self.child, ex.io.close(self.context, fd), self);
                    self.child.start();
                }
                pub fn getEnv(self: *Op) ex.UnstoppableEnv {
                    return self.receiver.getEnv().withStopToken(ex.NeverStopToken{});
                }
                pub fn setValue(self: *Op, _: *const Values) void {
                    self.receiver.setValue(&.{});
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    // A closed context rejected the request before submitting it.
                    // All other close errors may follow descriptor disposal.
                    if (err == error.ContextClosed) return self.closeDirect();
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.closeDirect();
                }
                fn closeDirect(self: *Op) void {
                    os.close(self.fd) catch |err| return self.receiver.setError(err);
                    self.receiver.setValue(&.{});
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
        context: Context = undefined,
        const Self = @This();
        pub const Close = ex.Sender(CloseImpl(Context));

        pub fn adopt(self: *Self, context: Context, fd: i32) void {
            std.debug.assert(self.control.fd == -1 and fd >= 0);
            self.* = .{ .context = context, .control = .{ .fd = fd, .refs = .init(1) } };
        }
        pub fn isVacant(self: *Self) bool {
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            return self.control.fd < 0;
        }
        pub fn view(self: *Self) View {
            self.control.mutex.lock();
            defer self.control.mutex.unlock();
            return .{ .context = self.context, .fd = self.control.fd, .control = &self.control };
        }
        pub fn release(self: *Self) !i32 {
            const ctl = &self.control;
            ctl.mutex.lock();
            defer ctl.mutex.unlock();
            if (ctl.refs.cmpxchgStrong(1, Control.closed, .acq_rel, .monotonic)) |refs| {
                return if (refs & Control.closed != 0) error.ResourceClosed else error.ResourceBusy;
            }
            const fd = ctl.fd;
            ctl.fd = -1;
            return fd;
        }
        /// Close cancels outstanding operations. The sender retires once all
        /// borrowed operations and their cleanup have finished.
        pub fn close(self: *Self) Close {
            return ex.asSender(CloseImpl(Context){ .context = self.context, .control = &self.control });
        }
    };
}

pub fn Guard(comptime Child: type) type {
    return struct {
        sender: Child,
        control: ?*Control,
        pub const Values = Child.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: ex.TypedReceiver(Values, R),
                control: ?*Control,
                child: ex.meta.OperationOf(Child, *Op) = undefined,
                local: ex.StopSource = .{},
                parent: ex.StopCallbackFor(R) = .{},
                owner: ex.StopCallback = .{},
                // The child owns the initial reference. A running stop callback
                // retains it until requestStop returns, including inline completion.
                pending: std.atomic.Value(usize) = .init(1),
                result: ex.Completion(Values) = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) ex.Env {
                    return self.receiver.getEnv().withStopToken(self.local.token());
                }
                pub fn start(self: *Op) void {
                    const token = self.receiver.getEnv().stop_token;
                    if (token.stopRequested()) return self.receiver.setStopped();
                    if (self.control) |control| {
                        if (!control.acquire()) return self.receiver.setError(error.ResourceClosed);
                        self.owner.init(control.stop.token(), self, cancel);
                    }
                    self.parent.init(token, self, cancel);
                    self.child.start();
                }
                fn cancel(ptr: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ptr));
                    if (!retain(&self.pending)) return;
                    _ = self.local.requestStop();
                    self.completeOne();
                }
                fn completeOne(self: *Op) void {
                    if (self.pending.fetchSub(1, .acq_rel) != 1) return;
                    self.parent.deinit();
                    self.owner.deinit();
                    self.local.deinit();
                    if (self.control) |control| control.drop();
                    self.receiver.complete(&self.result);
                }
                const Retired = struct {
                    op: *Op,
                    pub fn run(self: @This()) void {
                        self.op.completeOne();
                    }
                };
                fn retire(self: *Op, result: ex.Completion(Values)) void {
                    self.result = result;
                    ex.cleanupOperation(&self.child, Retired{ .op = self });
                }
                pub fn setValue(self: *Op, val: *const Values) void {
                    self.retire(.{ .value = val.* });
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.retire(.{ .err = err });
                }
                pub fn setStopped(self: *Op) void {
                    self.retire(.stopped);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .control = self.control };
            core.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn guard(control: ?*Control, sender: anytype) ex.Sender(Guard(@TypeOf(sender))) {
    return ex.asSender(Guard(@TypeOf(sender)){ .sender = sender, .control = control });
}

/// A descriptor and its metadata from an internal acquisition. Internal
/// callers must take responsibility for it on every successful completion.
pub fn Acquired(comptime Context: type, comptime Meta: type) type {
    return struct { context: Context, fd: i32, meta: Meta };
}

/// A one-shot transfer slot. Call take from a continuation before the
/// acquisition's operation is cleaned up, for example in then.
pub fn Ticket(comptime Context: type, comptime View: type, comptime Meta: type) type {
    return struct {
        slot: *std.atomic.Value(i32),
        context: Context,
        metadata: Meta,
        pub const borrowed_io_result = true;

        pub fn take(self: @This(), owner: *Owner(View, Context)) !void {
            if (self.slot.load(.acquire) < 0) return error.ResourceAlreadyTaken;
            if (!owner.isVacant()) return error.ResourceBusy;
            const fd = self.slot.swap(-1, .acq_rel);
            if (fd < 0) return error.ResourceAlreadyTaken;
            owner.adopt(self.context, fd);
        }
    };
}

pub fn Expose(comptime Context: type, comptime View: type, comptime Meta: type, comptime Acquire: type) type {
    const Transfer = Ticket(Context, View, Meta);
    return struct {
        sender: Acquire,
        pub const Values = ex.Values(.{Transfer});
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                slot: std.atomic.Value(i32) = .init(-1),
                child: ex.meta.OperationOf(Acquire, *Op) = undefined,
                receiver: ex.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn getEnv(self: *Op) ex.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    const fd = self.slot.swap(-1, .acq_rel);
                    if (fd >= 0) os.close(fd) catch {};
                    ex.cleanupOperation(&self.child, continuation);
                }
                pub fn setValue(self: *Op, values: *const Acquire.Values) void {
                    const a = values[0];
                    if (self.getEnv().stop_token.stopRequested()) {
                        os.close(a.fd) catch {};
                        return self.receiver.setStopped();
                    }
                    self.slot.store(a.fd, .release);
                    self.output = .{.{ .slot = &self.slot, .context = a.context, .metadata = a.meta }};
                    self.receiver.setValue(&self.output);
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            core.connectChild(&out.child, self.sender, out);
        }
    };
}

pub fn expose(comptime Context: type, comptime View: type, comptime Meta: type, sender: anytype) ex.Sender(Expose(Context, View, Meta, @TypeOf(sender))) {
    return ex.asSender(Expose(Context, View, Meta, @TypeOf(sender)){ .sender = sender });
}

pub fn Scoped(comptime Context: type, comptime View: type, comptime Acquire: type, comptime Handler: type) type {
    const Result = callable.InvokeResult(Handler, ex.Values(.{View}));
    const Use = callable.Payload(Result);
    const retains_result = @import("../execution/borrowed_io_result.zig").contains(Use.Values);
    return struct {
        sender: Acquire,
        handler: Handler,
        pub const Values = Use.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                handler: Handler,
                owner: Owner(View, Context) = .{},
                acquire: ex.meta.OperationOf(Acquire, *Op) = undefined,
                use: ex.meta.OperationOf(Use, UseReceiver) = undefined,
                use_connected: bool = false,
                close_op: ex.meta.OperationOf(Owner(View, Context).Close, CloseReceiver) = undefined,
                receiver: ex.TypedReceiver(Values, R),
                result: ex.Completion(Values) = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.acquire.start();
                }
                pub fn getEnv(self: *Op) ex.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    self.cleanupUse(CleanAcquire(@TypeOf(continuation)){ .op = self, .after = continuation });
                }
                fn cleanupUse(self: *Op, continuation: anytype) void {
                    if (!self.use_connected) return continuation.run();
                    self.use_connected = false;
                    ex.cleanupOperation(&self.use, continuation);
                }
                fn CleanAcquire(comptime Continuation: type) type {
                    return struct {
                        op: *Op,
                        after: Continuation,
                        pub fn run(self: @This()) void {
                            ex.cleanupOperation(&self.op.acquire, self.after);
                        }
                    };
                }
                pub fn setValue(self: *Op, values: *const Acquire.Values) void {
                    const value = values[0];
                    self.owner.adopt(value.context, value.fd);
                    if (self.getEnv().stop_token.stopRequested()) return self.closeWith(.stopped);
                    const result = callable.invokeStored(&self.handler, @as(ex.Values(.{View}), .{self.owner.view()}));
                    const sender = if (@typeInfo(Result) == .error_union)
                        result catch |err| return self.closeWith(.{ .err = err })
                    else
                        result;
                    core.connectChild(&self.use, sender, UseReceiver{ .op = self });
                    self.use_connected = true;
                    self.use.start();
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
                fn closeWith(self: *Op, result: ex.Completion(Values)) void {
                    self.result = result;
                    core.connectChild(&self.close_op, self.owner.close(), CloseReceiver{ .op = self });
                    self.close_op.start();
                }
                const UseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
                        return self.op.getEnv();
                    }
                    pub fn setValue(self: @This(), value: *const Values) void {
                        // A successful independent acquisition still owns the
                        // published ticket until the downstream consumes it.
                        if (retains_result) return self.op.closeWith(.{ .value = value.* });
                        self.retire(.{ .value = value.* });
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.retire(.{ .err = err });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.retire(.stopped);
                    }
                    fn retire(self: @This(), result: ex.Completion(Values)) void {
                        self.op.cleanupUse(Retired{ .op = self.op, .result = result });
                    }
                    const Retired = struct {
                        op: *Op,
                        result: ex.Completion(Values),
                        pub fn run(self: @This()) void {
                            self.op.closeWith(self.result);
                        }
                    };
                };
                const CloseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(_: @This()) ex.UnstoppableEnv {
                        return .{};
                    }
                    pub fn setValue(self: @This(), _: *const ex.Values(.{})) void {
                        self.op.receiver.complete(&self.op.result);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        if (self.op.result == .value)
                            return self.op.cleanupUse(CloseFailed{ .op = self.op, .err = err });
                        self.op.receiver.complete(&self.op.result);
                    }
                    const CloseFailed = struct {
                        op: *Op,
                        err: anyerror,
                        pub fn run(self: @This()) void {
                            self.op.receiver.setError(self.err);
                        }
                    };
                    pub fn setStopped(_: @This()) void {
                        unreachable;
                    }
                };
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .handler = self.handler };
            core.connectChild(&out.acquire, self.sender, out);
        }
    };
}

pub fn scoped(comptime Context: type, comptime View: type, sender: anytype, handler: anytype) ex.Sender(Scoped(Context, View, @TypeOf(sender), callable.Stored(@TypeOf(handler)))) {
    const S = Scoped(Context, View, @TypeOf(sender), callable.Stored(@TypeOf(handler)));
    return ex.asSender(S{ .sender = sender, .handler = handler });
}
