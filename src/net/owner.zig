//! A stable output slot. The reservation covers all work before publication.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const completions = @import("../protocol/completion.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const receivers = @import("../execution/receiver.zig");
const environment = @import("../protocol/environment.zig");
const resource = @import("../io/resource.zig");
const io = @import("../io/root.zig");
const raw = @import("../io/sender.zig");
const FixedFiles = @import("../backends/io_uring/fixed_files.zig");
const IoUring = @import("../backends/io_uring/context.zig");
const linux = std.os.linux;
const os = @import("../os/linux.zig");
const Address = @import("endpoint.zig").Address;
const Empty = @Tuple(&.{});

pub fn Slot(comptime C: type, comptime Data: type) type {
    const RawView = struct { context: C, fd: i32, control: ?*resource.Control };
    const Raw = resource.Owner(RawView, C);
    return struct {
        socket: Raw = .{},
        registration: if (C == *IoUring) ?FixedFiles.Registration else void = if (C == *IoUring) null else {},
        data: Data = undefined,
        phase: std.atomic.Value(Phase) = .init(.empty),
        const Self = @This();
        const Phase = enum(u8) { empty, opening, open, closing };

        pub fn context(self: *const Self) C {
            return self.socket.getContext();
        }
        pub fn fd(self: *const Self) i32 {
            return self.socket.control.fd;
        }
        pub fn control(self: *Self) *resource.Control {
            return &self.socket.control;
        }

        pub fn reserve(self: *Self) !void {
            if (self.phase.cmpxchgStrong(.empty, .opening, .acq_rel, .acquire) != null) return error.ResourceBusy;
        }
        pub fn abandon(self: *Self) void {
            self.phase.store(.empty, .release);
        }
        pub fn publish(self: *Self, ctx: C, descriptor: i32, data: Data) void {
            self.data = data;
            if (comptime C == *IoUring) {
                if (self.data.canRegister()) self.registration = FixedFiles.register(ctx, descriptor);
            }
            self.socket.adopt(ctx, descriptor);
            self.phase.store(.open, .release);
        }

        // Only guarded I/O can use a registration. Keep the real fd for
        // endpoint queries, shutdown, and close, including direct cleanup.
        pub fn fixedIndex(self: *const Self) ?u16 {
            if (comptime C == *IoUring) {
                if (self.registration) |file| return file.index;
            }
            return null;
        }
        pub fn recv(self: *const Self, buffer: []u8) io.Recv(C) {
            return raw.make(.recv, self.context(), .{ .recv = .{ .fd = self.fd(), .buffer = buffer, .flags = 0, .fixed_file = self.fixedIndex() } });
        }
        pub fn send(self: *const Self, buffer: []const u8) io.Send(C) {
            return raw.make(.send, self.context(), .{ .send = .{ .fd = self.fd(), .buffer = buffer, .flags = linux.MSG.NOSIGNAL, .fixed_file = self.fixedIndex() } });
        }
        pub fn accept(self: *const Self) io.Accept(C) {
            return raw.make(.accept, self.context(), .{ .accept = .{ .fd = self.fd(), .flags = linux.SOCK.CLOEXEC, .fixed_file = self.fixedIndex() } });
        }
        pub fn localEndpoint(self: *Self) !Address {
            return self.endpoint(false);
        }
        pub fn peerEndpoint(self: *Self) !Address {
            return self.endpoint(true);
        }
        fn endpoint(self: *Self, peer: bool) !Address {
            const ctl = self.control();
            if (self.phase.load(.acquire) != .open or !ctl.acquire()) return error.ResourceClosed;
            defer ctl.drop();
            var address: Address.SockAddr = .{};
            const descriptor = ctl.fd;
            _ = try os.checked(if (peer) linux.getpeername(descriptor, address.ptr(), &address.len) else linux.getsockname(descriptor, address.ptr(), &address.len));
            return Address.decode(&address);
        }
        pub fn discard(self: *Self) void {
            if (self.phase.load(.acquire) == .empty) return;
            if (self.phase.load(.acquire) != .open) @panic("zigexec: socket is still in use");
            self.socket.discard();
            self.retire();
        }
        fn retire(self: *Self) void {
            if (comptime C == *IoUring) {
                if (self.registration) |file| file.release();
                self.registration = null;
            }
            self.data.deinit();
            self.abandon();
        }
        pub const Close = fluent.Sender(Closer);
        pub fn close(self: *Self) Close {
            return fluent.asSender(Closer{ .slot = self });
        }
        const Closer = struct {
            slot: *Self,
            pub const Values = Empty;
            pub fn Operation(comptime R: type) type {
                return struct {
                    slot: *Self,
                    receiver: receivers.Receiver(Empty, R),
                    child: operation_contract.ChildOf(Raw.Close, *@This()) = undefined,
                    const Op = @This();
                    pub fn start(self: *Op) void {
                        if (self.slot.phase.cmpxchgStrong(.open, .closing, .acq_rel, .acquire)) |phase|
                            return self.receiver.setValue(if (phase == .empty) error.ResourceClosed else error.ResourceBusy);
                        receivers.connectChild(&self.child, self.slot.socket.close(), self);
                        self.child.start();
                    }
                    pub fn getEnv(self: *Op) environment.WithToken(receiver_contract.EnvOf(R), tokens.NeverStopToken) {
                        return self.receiver.getEnv().withStopToken(tokens.NeverStopToken{});
                    }
                    pub fn setValue(self: *Op, result: anyerror!Empty) void {
                        _ = result catch |err| return self.finish(.{ .err = err });
                        self.finish(.{ .value = .{} });
                    }
                    pub fn setStopped(_: *Op) void {
                        unreachable;
                    }
                    fn finish(self: *Op, completion: completions.Completion(Empty)) void {
                        self.slot.retire();
                        self.receiver.complete(completion);
                    }
                };
            }
            pub fn connectInto(self: Closer, out: anytype, receiver: anytype) void {
                out.* = .{ .slot = self.slot, .receiver = .init(receiver) };
            }
        };
    };
}
