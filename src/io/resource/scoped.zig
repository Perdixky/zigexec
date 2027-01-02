//! Movable descriptor tickets and independently allocated resource handles.
const std = @import("std");
const operation_contract = @import("../../protocol/operation.zig");
const receiver_contract = @import("../../protocol/receiver.zig");
const tokens = @import("../../protocol/stop_token.zig");
const lifetime = @import("../../execution/cleanup.zig");
const receivers = @import("../../execution/receiver.zig");
const environment = @import("../../protocol/environment.zig");
const fluent = @import("../../execution/sender.zig");
const os = @import("../../os/linux.zig");
const Owner = @import("control.zig").Owner;
const Empty = @Tuple(&.{});

/// A descriptor and its metadata from an internal acquisition. Internal
/// callers must take responsibility for it on every successful completion.
pub fn Acquired(comptime Context: type, comptime Meta: type) type {
    return struct { context: Context, fd: i32, meta: Meta };
}

/// A small descriptor travels by value. No pointer into the acquisition is retained.
pub fn Ticket(comptime Context: type, comptime View: type, comptime Meta: type) type {
    return struct {
        fd: i32,
        context: Context,
        metadata: Meta,
        guard: @import("../../detail/move_guard.zig").MoveGuard = .init(.live),
        const Self = @This();

        pub fn take(self: *Self, owner: *Owner(View, Context)) !void {
            if (self.fd < 0) return error.ResourceAlreadyTaken;
            if (!owner.tryReserve()) return error.ResourceBusy;
            owner.commitAdopt(self.context, self.fd);
            self.guard.transition(.moved);
            self.fd = -1;
        }
        pub fn move(self: *Self) Self {
            self.guard.assertEql(.live);
            const value = self.*;
            self.guard.transition(.moved);
            self.fd = -1;
            return value;
        }
        pub fn deinit(self: *Self) void {
            if (self.fd < 0) return;
            os.close(self.fd) catch {};
            self.guard.transition(.released);
            self.fd = -1;
        }
    };
}

/// The pointed-to owner has a stable address even when a completion is
/// relocated. Only the last receiver owns the allocation and its descriptor.
pub fn Handle(comptime T: type, comptime View: type) type {
    return struct {
        guard: @import("../../detail/move_guard.zig").MoveGuard = .init(.live),
        ptr: ?*T = null,
        allocator: std.mem.Allocator = undefined,
        const Self = @This();
        const Drain = fluent.Sender(CloseAll(T, 1));

        pub fn init(allocator: std.mem.Allocator) !Self {
            const ptr = try allocator.create(T);
            ptr.* = .{};
            return .{ .ptr = ptr, .allocator = allocator };
        }
        pub fn view(self: Self) View {
            self.guard.assertEql(.live);
            if (comptime @hasDecl(View, "fromOwner")) return View.fromOwner(self.ptr.?);
            return self.ptr.?.view();
        }
        pub fn move(self: *Self) Self {
            self.guard.assertEql(.live);
            const value = self.*;
            self.ptr = null;
            self.guard.transition(.moved);
            return value;
        }
        fn destroy(self: *Self) void {
            const ptr = self.ptr orelse return;
            self.ptr = null;
            self.guard.transition(.released);
            self.allocator.destroy(ptr);
        }
        /// An undelivered handle has no outstanding users. For active work
        /// use closeAsync to cancel and drain first.
        pub fn deinit(self: *Self) void {
            const ptr = self.ptr orelse return;
            ptr.discard();
            self.destroy();
        }
        /// Keep the handle in place until the close sender completes.
        pub fn closeAsync(self: *Self) Drain.Then(destroy, .{*Self}) {
            const drain: Drain = .{ .inner = if (self.ptr) |ptr| .{ .owners = .{ptr} } else .{} };
            return drain.then(destroy, .{self});
        }
    };
}

pub fn Expose(comptime Context: type, comptime View: type, comptime Meta: type, comptime Acquire: type) type {
    return Open(Context, View, Meta, Acquire, false);
}
pub fn expose(comptime Context: type, comptime View: type, comptime Meta: type, sender: anytype) fluent.Sender(Expose(Context, View, Meta, @TypeOf(sender))) {
    return .{ .inner = .{ .sender = sender } };
}

pub fn Owned(comptime Context: type, comptime View: type, comptime Acquire: type) type {
    return Open(Context, View, void, Acquire, true);
}
pub fn owned(comptime Context: type, comptime View: type, sender: anytype) fluent.Sender(Owned(Context, View, @TypeOf(sender))) {
    return .{ .inner = .{ .sender = sender } };
}

fn Open(comptime Context: type, comptime View: type, comptime Meta: type, comptime Acquire: type, comptime stable: bool) type {
    const Transfer = if (stable) Handle(Owner(View, Context), View) else Ticket(Context, View, Meta);
    return struct {
        sender: Acquire,
        pub const Values = @Tuple(&.{Transfer});
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                child: operation_contract.ChildOf(Acquire, *Op) = undefined,
                receiver: receivers.Receiver(Values, R),
                const Op = @This();
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;

                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn transfer(self: *Op, a: Acquired(Context, Meta)) !Transfer {
                    if (!stable) return .{ .fd = a.fd, .context = a.context, .metadata = a.meta };
                    const value = try Transfer.init(try self.getEnv().getAllocator());
                    value.ptr.?.adopt(a.context, a.fd);
                    return value;
                }
                pub fn setValue(self: *Op, result: anyerror!Acquire.Values) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    const a = values[0];
                    if (self.getEnv().stop_token.stopRequested()) {
                        os.close(a.fd) catch {};
                        return self.receiver.setStopped();
                    }
                    const handle = self.transfer(a) catch |err| {
                        os.close(a.fd) catch {};
                        return self.receiver.setValue(err);
                    };
                    self.receiver.setValue(.{handle});
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            receivers.connectChild(&out.child, self.sender, out);
        }
    };
}

/// Implicit close is best effort. In particular a pipe writer may have
/// already closed to signal EOF. Always drain every remaining owner.
pub fn CloseAll(comptime T: type, comptime count: usize) type {
    return struct {
        owners: ?[count]*T = null,
        pub const Values = Empty;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                work: Self,
                target: receivers.Receiver(Empty, R),
                index: usize = 0,
                child: operation_contract.ChildOf(T.Close, *Op) = undefined,
                retirement: lifetime.Cleanup(operation_contract.ChildOf(T.Close, *Op), Op, start) = .{},
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.index == count or self.work.owners == null)
                        return self.target.setValue(Empty{});
                    const owner = self.work.owners.?[self.index];
                    self.index += 1;
                    receivers.connectChild(&self.child, owner.close(), self);
                    self.child.start();
                }
                pub fn getEnv(self: *Op) environment.WithToken(receiver_contract.EnvOf(R), tokens.NeverStopToken) {
                    return self.target.getEnv().withStopToken(tokens.NeverStopToken{});
                }
                pub fn setValue(self: *Op, _: anyerror!Empty) void {
                    self.retirement.start(&self.child, self);
                }
                pub fn setStopped(self: *Op) void {
                    self.setValue(.{});
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, target: anytype) void {
            out.* = .{ .work = self, .target = .init(target) };
        }
    };
}
