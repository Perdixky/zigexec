const std = @import("std");
const fluent = @import("../execution/sender.zig");
const io = @import("../io/root.zig");
const time = @import("../time/root.zig");
const endpoint = @import("endpoint.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const lookup = @import("address_lookup.zig");

pub const Endpoint = endpoint.Endpoint;
pub const Address = endpoint.Address;

pub const Options = struct {
    worker: ?*io.Worker = null,
    deadline: ?time.Instant = null,
};

pub const Addresses = struct {
    guard: @import("../detail/move_guard.zig").MoveGuard = .init(.live),
    items: []Address,
    identity: Endpoint,
    allocator: std.mem.Allocator,
    pub fn move(self: *Addresses) Addresses {
        self.guard.assertEql(.live);
        const result = self.*;
        self.guard.transition(.moved);
        self.items = &.{};
        return result;
    }
    pub fn deinit(self: *Addresses) void {
        self.allocator.free(self.items);
        self.guard.transition(.released);
        self.items = &.{};
    }
};

pub const List = Addresses;

const Lookup = struct {
    host: Endpoint.Host,
    allocator: std.mem.Allocator,
    pub const Values = @Tuple(&.{[]Address});
    pub fn run(self: Lookup) !Values {
        const hostname = std.Io.net.HostName.init(self.host.hostname()) catch return error.AddressResolutionFailed;
        return .{lookup.lookup(self.allocator, hostname, self.host.port) catch |err| switch (err) {
            error.OutOfMemory, error.NoAddressReturned => return err,
            else => return error.AddressResolutionFailed,
        }};
    }
    pub fn discard(self: Lookup, values: Values) void {
        self.allocator.free(values[0]);
    }
};

const Job = io.Worker.DetachedJob(Lookup);

pub fn Resolve(comptime C: type) type {
    return fluent.Sender(ResolveImpl(C));
}

pub fn resolve(context: anytype, endpoint_value: ?Endpoint, options: Options) Resolve(@TypeOf(context)) {
    return fluent.asSender(ResolveImpl(@TypeOf(context)){ .context = context, .endpoint_value = endpoint_value, .options = options });
}

fn ResolveImpl(comptime C: type) type {
    return struct {
        context: C,
        endpoint_value: ?Endpoint,
        options: Options,
        const Self = @This();
        pub const Values = @Tuple(&.{List});

        pub fn Operation(comptime R: type) type {
            return struct {
                const Collect = Job.Then(SaveAddresses, .{});
                const Timed = time.WithOptionalDeadline(C, Collect);
                sender: Self,
                receiver: receivers.Receiver(Values, R),
                child: ChildOp = .{},
                addresses: ?[]Address = null,
                const Op = @This();
                const ChildOp = child_slots.DynamicChild(Timed, *Op);
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    const s = self.sender;
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (s.options.deadline) |deadline| if (deadline.nanoseconds <= time.Instant.now().nanoseconds)
                        return self.receiver.setValue(error.TimedOut);
                    switch (s.endpoint_value orelse return self.receiver.setValue(error.MissingEndpoint)) {
                        .address => |address| self.save(&.{address}),
                        .name => |host| {
                            const worker = s.options.worker orelse return self.receiver.setValue(error.MissingResolverWorker);
                            const job = io.Worker.detachedJob(worker, Lookup{ .host = host, .allocator = worker.allocator }).then(SaveAddresses, .{self});
                            self.child.connect(time.withOptionalDeadline(s.context, job, s.options.deadline), self);
                            self.child.start();
                        },
                    }
                }
                fn save(self: *Op, addresses: []const Address) void {
                    const allocator = self.getEnv().getAllocator() catch |err| {
                        self.releaseAddresses();
                        return self.receiver.setValue(err);
                    };
                    const items = allocator.dupe(Address, addresses);
                    self.releaseAddresses();
                    self.receiver.setValue(Values{.{
                        .items = items catch |err| return self.receiver.setValue(err),
                        .identity = self.sender.endpoint_value.?,
                        .allocator = allocator,
                    }});
                }
                const SaveAddresses = struct {
                    op: *Op,
                    pub fn call(self: @This(), addresses: []Address) void {
                        self.op.addresses = addresses;
                    }
                };
                fn releaseAddresses(self: *Op) void {
                    if (self.addresses) |addresses| {
                        self.addresses = null;
                        self.sender.options.worker.?.allocator.free(addresses);
                    }
                }
                pub fn setValue(self: *Op, result: anyerror!Collect.Values) void {
                    _ = result catch |err| {
                        self.releaseAddresses();
                        self.receiver.setValue(err);
                        return;
                    };
                    self.save(self.addresses.?);
                }
                pub fn setStopped(self: *Op) void {
                    self.releaseAddresses();
                    self.receiver.setStopped();
                }
                pub fn deinit(self: *Op) lifetime.DeinitResult(ChildOp) {
                    return lifetime.cleanupOperation(&self.child);
                }
                pub fn reset(self: *Op) lifetime.ResetResult(ChildOp) {
                    return lifetime.resetOperation(&self.child);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}
