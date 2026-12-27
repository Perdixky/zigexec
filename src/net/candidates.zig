const std = @import("std");
const fluent = @import("../execution/sender.zig");
const io = @import("../io/root.zig");
const time = @import("../time/root.zig");
const endpoint = @import("endpoint.zig");
const core = @import("../execution/protocol.zig");
const lookup = @import("address_lookup.zig");

pub const Endpoint = endpoint.Endpoint;
pub const Address = endpoint.Address;

pub const Options = struct {
    worker: ?*io.Worker = null,
    deadline: ?time.Instant = null,
};

pub const Addresses = struct {
    items: []Address,
    identity: Endpoint,
    allocator: std.mem.Allocator,
    pub fn deinit(self: *Addresses) void {
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

pub const List = struct {
    slot: *Slot,
    pub const borrowed_result = true;
    const Slot = struct {
        available: std.atomic.Value(bool) = .init(false),
        value: Addresses = undefined,
    };
    pub fn take(self: List) !Addresses {
        if (!self.slot.available.swap(false, .acq_rel)) return error.ResourceAlreadyTaken;
        return self.slot.value;
    }
};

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
                pub const deinit_children = .{"child"};
                sender: Self,
                receiver: core.TypedReceiver(Values, R),
                slot: List.Slot = .{},
                output: Values = undefined,
                child: core.DynamicChild(Timed, *Op) = .{},
                addresses: ?[]Address = null,
                const Op = @This();
                pub fn getEnv(self: *Op) core.EnvOf(R) {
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
                pub const reset = deinit;
                pub fn deinit(self: *Op) void {
                    if (self.slot.available.swap(false, .acq_rel)) self.slot.value.deinit();
                }
                fn save(self: *Op, addresses: []const Address) void {
                    const allocator = self.getEnv().getAllocator() catch |err| {
                        self.releaseAddresses();
                        return self.receiver.setValue(err);
                    };
                    const items = allocator.dupe(Address, addresses);
                    self.releaseAddresses();
                    self.slot.value = .{
                        .items = items catch |err| return self.receiver.setValue(err),
                        .identity = self.sender.endpoint_value.?,
                        .allocator = allocator,
                    };
                    self.slot.available.store(true, .release);
                    self.output = .{.{ .slot = &self.slot }};
                    self.receiver.setValue(&self.output);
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
                pub fn setValue(self: *Op, result: anyerror!*const Collect.Values) void {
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
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}
