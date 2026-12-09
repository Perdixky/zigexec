//! One-shot transfer tickets (Expose) and lexically scoped fd ownership (Scoped).
const std = @import("std");
const core = @import("../../execution/protocol.zig");
const fluent = @import("../../execution/sender.zig");
const callable = @import("../../detail/callable.zig");
const borrowed = @import("../../execution/borrowed_result.zig");
const os = @import("../../os/linux.zig");
const Owner = @import("control.zig").Owner;
const Empty = @Tuple(&.{});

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
        pub const borrowed_result = true;

        pub fn take(self: @This(), owner: *Owner(View, Context)) !void {
            if (self.slot.load(.acquire) < 0) return error.ResourceAlreadyTaken;
            if (!owner.tryReserve()) return error.ResourceBusy;
            const fd = self.slot.swap(-1, .acq_rel);
            if (fd < 0) {
                owner.cancelReserve();
                return error.ResourceAlreadyTaken;
            }
            owner.commitAdopt(self.context, fd);
        }
    };
}

pub fn Expose(comptime Context: type, comptime View: type, comptime Meta: type, comptime Acquire: type) type {
    const Transfer = Ticket(Context, View, Meta);
    return struct {
        sender: Acquire,
        pub const Values = @Tuple(&.{Transfer});
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                slot: std.atomic.Value(i32) = .init(-1),
                child: core.OperationOf(Acquire, *Op) = undefined,
                receiver: core.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    const fd = self.slot.swap(-1, .acq_rel);
                    if (fd >= 0) os.close(fd) catch {};
                    core.cleanupOperation(&self.child, continuation);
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

pub fn expose(comptime Context: type, comptime View: type, comptime Meta: type, sender: anytype) fluent.Sender(Expose(Context, View, Meta, @TypeOf(sender))) {
    return fluent.asSender(Expose(Context, View, Meta, @TypeOf(sender)){ .sender = sender });
}

pub fn Scoped(comptime Context: type, comptime View: type, comptime Acquire: type, comptime Handler: type) type {
    const Result = callable.InvokeResult(Handler, @Tuple(&.{View}));
    const Use = callable.Payload(Result);
    const retains_result = borrowed.contains(Use.Values);
    return struct {
        sender: Acquire,
        handler: Handler,
        pub const Values = Use.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                handler: Handler,
                owner: Owner(View, Context) = .{},
                acquire: core.OperationOf(Acquire, *Op) = undefined,
                use: core.OperationOf(Use, UseReceiver) = undefined,
                use_connected: bool = false,
                close_op: core.OperationOf(Owner(View, Context).Close, CloseReceiver) = undefined,
                receiver: core.TypedReceiver(Values, R),
                result: core.Completion(Values) = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.acquire.start();
                }
                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    self.cleanupUse(CleanAcquire(@TypeOf(continuation)){ .op = self, .after = continuation });
                }
                fn cleanupUse(self: *Op, continuation: anytype) void {
                    if (!self.use_connected) return continuation.run();
                    self.use_connected = false;
                    core.cleanupOperation(&self.use, continuation);
                }
                fn CleanAcquire(comptime Continuation: type) type {
                    return struct {
                        op: *Op,
                        after: Continuation,
                        pub fn run(self: @This()) void {
                            core.cleanupOperation(&self.op.acquire, self.after);
                        }
                    };
                }
                pub fn setValue(self: *Op, values: *const Acquire.Values) void {
                    const value = values[0];
                    self.owner.adopt(value.context, value.fd);
                    if (self.getEnv().stop_token.stopRequested()) return self.closeWith(.stopped);
                    const result = callable.invokeStored(&self.handler, @as(@Tuple(&.{View}), .{self.owner.view()}));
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
                fn closeWith(self: *Op, result: core.Completion(Values)) void {
                    self.result = result;
                    core.connectChild(&self.close_op, self.owner.close(), CloseReceiver{ .op = self });
                    self.close_op.start();
                }
                const UseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) core.EnvOf(R) {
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
                    fn retire(self: @This(), result: core.Completion(Values)) void {
                        self.op.cleanupUse(Retired{ .op = self.op, .result = result });
                    }
                    const Retired = struct {
                        op: *Op,
                        result: core.Completion(Values),
                        pub fn run(self: @This()) void {
                            self.op.closeWith(self.result);
                        }
                    };
                };
                const CloseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(_: @This()) core.UnstoppableEnv {
                        return .{};
                    }
                    pub fn setValue(self: @This(), _: *const Empty) void {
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

pub fn scoped(comptime Context: type, comptime View: type, sender: anytype, handler: anytype) fluent.Sender(Scoped(Context, View, @TypeOf(sender), callable.Stored(@TypeOf(handler)))) {
    const S = Scoped(Context, View, @TypeOf(sender), callable.Stored(@TypeOf(handler)));
    return fluent.asSender(S{ .sender = sender, .handler = handler });
}
