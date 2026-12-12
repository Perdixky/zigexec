//! A stable output slot. The reservation covers all work before publication.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const core = @import("../execution/protocol.zig");
const resource = @import("../io/resource.zig");
const linux = std.os.linux;
const os = @import("../os/linux.zig");
const Address = @import("endpoint.zig").Address;
const Empty = @Tuple(&.{});

pub fn Slot(comptime C: type, comptime Data: type) type {
    const RawView = struct { context: C, fd: i32, control: ?*resource.Control };
    const Raw = resource.Owner(RawView, C);
    return struct {
        socket: Raw = .{},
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
            self.socket.adopt(ctx, descriptor);
            self.phase.store(.open, .release);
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
                    receiver: core.TypedReceiver(Empty, R),
                    child: core.OperationOf(Raw.Close, *@This()) = undefined,
                    const Op = @This();
                    pub fn start(self: *Op) void {
                        if (self.slot.phase.cmpxchgStrong(.open, .closing, .acq_rel, .acquire)) |phase|
                            return self.receiver.setError(if (phase == .empty) error.ResourceClosed else error.ResourceBusy);
                        core.connectChild(&self.child, self.slot.socket.close(), self);
                        self.child.start();
                    }
                    pub fn getEnv(self: *Op) core.UnstoppableEnv {
                        return self.receiver.getEnv().withStopToken(core.NeverStopToken{});
                    }
                    pub fn setValue(self: *Op, _: *const Empty) void {
                        self.finish(.{ .value = .{} });
                    }
                    pub fn setError(self: *Op, err: anyerror) void {
                        self.finish(.{ .err = err });
                    }
                    pub fn setStopped(_: *Op) void {
                        unreachable;
                    }
                    fn finish(self: *Op, completion: core.Completion(Empty)) void {
                        self.slot.data.deinit();
                        self.slot.abandon();
                        self.receiver.complete(&completion);
                    }
                };
            }
            pub fn connectInto(self: Closer, out: anytype, receiver: anytype) void {
                out.* = .{ .slot = self.slot, .receiver = .init(receiver) };
            }
        };
    };
}
