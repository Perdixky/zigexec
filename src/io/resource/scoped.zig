//! One-shot transfer tickets (Expose) and operation-owned fd senders (Owned).
const std = @import("std");
const core = @import("../../execution/protocol.zig");
const fluent = @import("../../execution/sender.zig");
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
                pub const deinit_children = .{"child"};
                slot: std.atomic.Value(i32) = .init(-1),
                child: core.OperationOf(Acquire, *Op) = undefined,
                receiver: core.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();
                pub const __zigexec_repeated = core.isRepeated(R);

                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                // Close any untaken descriptor before overwriting the ticket.
                pub const reset = deinit;
                pub fn deinit(self: *Op) void {
                    const fd = self.slot.swap(-1, .acq_rel);
                    if (fd >= 0) os.close(fd) catch {};
                }
                pub fn setValue(self: *Op, result: anyerror!*const Acquire.Values) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    const a = values[0];
                    if (self.getEnv().stop_token.stopRequested()) {
                        os.close(a.fd) catch {};
                        return self.receiver.setStopped();
                    }
                    self.slot.store(a.fd, .release);
                    self.output = .{.{ .slot = &self.slot, .context = a.context, .metadata = a.meta }};
                    self.receiver.setValue(&self.output);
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

/// Operation-owned resource sender. Publishes a borrowed View on the value
/// channel and asynchronously closes the underlying Owner during cleanup.
pub fn Owned(comptime Context: type, comptime View: type, comptime Acquire: type) type {
    if (!@import("../../execution/borrowed_result.zig").contains(View))
        @compileError("zigexec.io.resource.Owned: View must declare pub const borrowed_result = true");
    return struct {
        sender: Acquire,
        pub const Values = @Tuple(&.{View});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"acquire"};
                deinit_state: core.DeinitStorage(.{ core.DeinitKind.async_cleanup, core.OperationOf(Acquire, *Op) }) = .{},
                owner: Owner(View, Context) = .{},
                acquire: core.OperationOf(Acquire, *Op) = undefined,
                close_op: core.OperationOf(Owner(View, Context).Close, CloseReceiver) = undefined,
                close_after: core.CleanupContinuation = .noop,
                opened: bool = false,
                receiver: core.TypedReceiver(Values, R),
                output: Values = undefined,
                const Op = @This();
                pub const __zigexec_repeated = core.isRepeated(R);

                pub fn start(self: *Op) void {
                    self.acquire.start();
                }
                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                // Closing the borrowed view may have to wait for in-flight I/O.
                pub const reset = deinitAsync;
                pub fn deinitAsync(self: *Op, continuation: anytype) void {
                    if (self.opened) {
                        self.opened = false;
                        self.close_after = core.CleanupContinuation.fromValue(continuation);
                        core.connectChild(&self.close_op, self.owner.close(), CloseReceiver{ .op = self });
                        self.close_op.start();
                        return;
                    }
                    continuation.run();
                }
                pub fn setValue(self: *Op, result: anyerror!*const Acquire.Values) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    const value = values[0];
                    if (self.getEnv().stop_token.stopRequested()) {
                        os.close(value.fd) catch {};
                        return self.receiver.setStopped();
                    }
                    self.owner.adopt(value.context, value.fd);
                    self.opened = true;
                    self.output = .{self.owner.view()};
                    self.receiver.setValue(&self.output);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
                const CloseReceiver = struct {
                    op: *Op,
                    pub fn getEnv(_: @This()) core.UnstoppableEnv {
                        return .{};
                    }
                    pub fn setValue(self: @This(), _: anyerror!*const Empty) void {
                        self.finish();
                    }
                    pub fn setStopped(_: @This()) void {
                        unreachable;
                    }
                    fn finish(self: @This()) void {
                        const after = self.op.close_after;
                        after.run();
                    }
                };
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            core.connectChild(&out.acquire, self.sender, out);
        }
    };
}

pub fn owned(comptime Context: type, comptime View: type, sender: anytype) fluent.Sender(Owned(Context, View, @TypeOf(sender))) {
    return fluent.asSender(Owned(Context, View, @TypeOf(sender)){ .sender = sender });
}
