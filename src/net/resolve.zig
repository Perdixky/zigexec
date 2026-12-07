const std = @import("std");
const ex = @import("../root.zig");
const net = @import("root.zig");
const res = @import("../io/resource.zig");
const core = @import("../execution/protocol.zig");

pub const Options = struct { allocator: std.mem.Allocator, worker: *ex.io.Worker };
pub const DialHostOptions = struct { resolve: Options, deadline: ?ex.time.Instant = null };

pub const Addresses = struct {
    items: []net.Endpoint,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Addresses) void {
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

pub const AddressList = struct {
    slot: *Slot,
    pub const borrowed_io_result = true;

    const Slot = struct {
        available: std.atomic.Value(bool) = .init(false),
        addresses: Addresses = undefined,
    };

    /// Transfer the allocation during a downstream continuation.
    pub fn take(self: AddressList) !Addresses {
        if (!self.slot.available.swap(false, .acq_rel)) return error.ResourceAlreadyTaken;
        return self.slot.addresses;
    }
};

const Lookup = struct {
    host: []const u8,
    port: u16,
    numeric: ?net.Endpoint,
    allocator: std.mem.Allocator,
    pub const Values = ex.Values(.{Addresses});

    pub fn discard(_: Lookup, value: Values) void {
        var addresses = value[0];
        addresses.deinit();
    }

    pub fn run(self: Lookup) !Values {
        if (self.numeric) |address| {
            const list = try self.allocator.alloc(net.Endpoint, 1);
            list[0] = address;
            return .{.{ .items = list, .allocator = self.allocator }};
        }
        const hostname = try std.Io.net.HostName.init(self.host);
        const addresses = try @import("address_lookup.zig").lookup(self.allocator, hostname, self.port);
        return .{.{ .items = addresses, .allocator = self.allocator }};
    }
};

const Job = ex.Sender(ex.io.Worker.Job(Lookup));

fn lookup(host: []const u8, port: u16, options: Options) Job {
    const numeric = net.Endpoint.parse(host, port) catch null;
    return ex.io.Worker.job(if (numeric == null) options.worker else null, Lookup{
        .host = host,
        .port = port,
        .numeric = numeric,
        .allocator = options.allocator,
    });
}

const ResolveRaw = struct {
    lookup: Job,
    pub const Values = ex.Values(.{AddressList});

    pub fn Operation(comptime R: type) type {
        return struct {
            child: ex.meta.OperationOf(Job, *Op) = undefined,
            receiver: ex.TypedReceiver(Values, R),
            slot: AddressList.Slot = .{},
            output: Values = undefined,
            const Op = @This();

            pub fn start(self: *Op) void {
                self.child.start();
            }
            pub fn cleanup(self: *Op, continuation: anytype) void {
                if (self.slot.available.swap(false, .acq_rel)) self.slot.addresses.deinit();
                continuation.run();
            }
            pub fn getEnv(self: *Op) ex.EnvOf(R) {
                return self.receiver.getEnv();
            }
            pub fn setValue(self: *Op, values: *const Job.Values) void {
                self.slot.addresses = values[0];
                self.slot.available.store(true, .release);
                self.output = .{.{ .slot = &self.slot }};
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
    pub fn connectInto(self: ResolveRaw, out: anytype, receiver: anytype) void {
        out.* = .{ .receiver = .init(receiver) };
        core.connectChild(&out.child, self.lookup, out);
    }
};

pub const Resolve = ex.Sender(ResolveRaw);

pub fn resolve(host: []const u8, port: u16, options: Options) Resolve {
    return ex.asSender(ResolveRaw{ .lookup = lookup(host, port, options) });
}

fn DialHostRaw(comptime C: type) type {
    const Dial = @TypeOf(net.dialRaw(@as(C, undefined), undefined, .{}));
    return struct {
        context: C,
        host: []const u8,
        port: u16,
        options: DialHostOptions,
        pub const Values = Dial.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                sender: Self,
                receiver: ex.TypedReceiver(Values, R),
                job: ex.meta.OperationOf(Job, LookupReceiver) = undefined,
                dial_op: ex.meta.OperationOf(Dial, DialReceiver) = undefined,
                list: ?Addresses = null,
                index: usize = 0,
                failure: anyerror = error.NoAddressReturned,
                task: ex.ScheduleTask = .{ .run = dialNext },
                output: Values = undefined,
                const Op = @This();

                pub fn start(self: *Op) void {
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    if (self.expired()) return self.receiver.setError(error.TimedOut);
                    const s = self.sender;
                    core.connectChild(&self.job, lookup(s.host, s.port, s.options.resolve), LookupReceiver{ .op = self });
                    self.job.start();
                }
                fn expired(self: *Op) bool {
                    const deadline = self.sender.options.deadline orelse return false;
                    return deadline.nanoseconds <= ex.time.Instant.now().nanoseconds;
                }
                fn schedule(self: *Op) void {
                    (ex.TrampolineScheduler{}).submit(&self.task) catch |err| switch (err) {};
                }
                fn dialNext(task: *ex.ScheduleTask) void {
                    const self: *Op = @fieldParentPtr("task", task);
                    if (self.receiver.getEnv().stop_token.stopRequested()) return self.finish(.stopped);
                    if (self.expired()) return self.finish(.{ .err = error.TimedOut });
                    const addresses = self.list.?.items;
                    if (self.index == addresses.len) return self.finish(.{ .err = self.failure });
                    const address = addresses[self.index];
                    self.index += 1;
                    core.connectChild(&self.dial_op, net.dialRaw(self.sender.context, address, .{ .deadline = self.sender.options.deadline }), DialReceiver{ .op = self });
                    self.dial_op.start();
                }
                fn finish(self: *Op, result: ex.Completion(Values)) void {
                    if (self.list) |*addresses| addresses.deinit();
                    if (result == .value) {
                        self.output = result.value;
                        return self.receiver.setValue(&self.output);
                    }
                    self.receiver.complete(&result);
                }

                const LookupReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), addresses: *const Job.Values) void {
                        self.op.list = addresses[0];
                        self.op.schedule();
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.op.finish(.{ .err = if (self.op.expired()) error.TimedOut else err });
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.finish(.stopped);
                    }
                };

                const DialReceiver = struct {
                    op: *Op,
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), values: *const Dial.Values) void {
                        self.op.finish(.{ .value = values.* });
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        if (err == error.TimedOut or err == error.ContextClosed or err == error.FileDescriptorQuotaExceeded or err == error.SystemResources)
                            return self.op.finish(.{ .err = err });
                        self.op.failure = err;
                        self.op.schedule();
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.finish(.stopped);
                    }
                };
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .sender = self, .receiver = .init(receiver) };
        }
    };
}

pub fn DialHost(comptime C: type) type {
    return ex.Sender(res.Expose(C, net.TcpStreamView(C), void, ex.Sender(DialHostRaw(C))));
}
pub fn dialHost(context: anytype, host: []const u8, port: u16, options: DialHostOptions) DialHost(@TypeOf(context)) {
    const C = @TypeOf(context);
    return res.expose(C, net.TcpStreamView(C), void, ex.asSender(DialHostRaw(C){ .context = context, .host = host, .port = port, .options = options }));
}
