const std = @import("std");
const Endpoint = @import("endpoint.zig").Endpoint;
const HostName = std.Io.net.HostName;
const Queue = std.Io.Queue(HostName.LookupResult);

pub fn lookup(allocator: std.mem.Allocator, hostname: HostName, port: u16) ![]Endpoint {
    return collect(allocator, Lookup{ .hostname = hostname, .port = port });
}

const Lookup = struct {
    hostname: HostName,
    port: u16,

    fn run(self: Lookup, io: std.Io, queue: *Queue) !void {
        // HostName.lookup closes its output queue on every return path.
        try self.hostname.lookup(io, queue, .{ .port = self.port });
    }
};

/// The worker consumes while one helper produces. Even on allocation failure
/// drain the queue, so the helper can return and all borrowed inputs can retire.
fn collect(allocator: std.mem.Allocator, producer: anytype) ![]Endpoint {
    const Job = struct {
        producer: @TypeOf(producer),
        queue: *Queue,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            var threaded: std.Io.Threaded = .init_single_threaded;
            self.producer.run(threaded.io(), self.queue) catch |err| {
                self.failure = err;
            };
        }
    };
    var scratch: [16]HostName.LookupResult = undefined;
    var queue = Queue.init(&scratch);
    var job: Job = .{ .producer = producer, .queue = &queue };
    const helper = try std.Thread.spawn(.{}, Job.run, .{&job});
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var addresses: std.ArrayList(Endpoint) = .empty;
    defer addresses.deinit(allocator);
    var allocation_failed = false;
    while (queue.getOneUncancelable(io)) |entry| {
        if (allocation_failed) continue;
        const address = switch (entry) {
            .canonical_name => continue,
            .address => |address| address,
        };
        const endpoint: Endpoint = switch (address) {
            .ip4 => |ip| .{ .ipv4 = .{ .address = ip.bytes, .port = ip.port } },
            .ip6 => |ip| .{ .ipv6 = .{ .address = ip.bytes, .port = ip.port, .scope_id = ip.interface.index } },
        };
        addresses.append(allocator, endpoint) catch {
            allocation_failed = true;
        };
    } else |err| switch (err) {
        error.Closed => {},
    }
    helper.join();
    if (job.failure) |err| return err;
    if (allocation_failed) return error.OutOfMemory;
    if (addresses.items.len == 0) return error.NoAddressReturned;
    return addresses.toOwnedSlice(allocator);
}

test "a single lookup drains multiple batches in order, even when allocation fails" {
    const Many = struct {
        fn run(_: @This(), io: std.Io, queue: *Queue) !void {
            defer queue.close(io);
            for (0..33) |i| try queue.putOneUncancelable(io, .{
                .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, @intCast(i) }, .port = 42 } },
            });
        }
    };
    const allocator = std.testing.allocator;
    const addresses = try collect(allocator, Many{});
    defer allocator.free(addresses);
    try std.testing.expectEqual(33, addresses.len);
    for (addresses, 0..) |address, i|
        try std.testing.expectEqual(@as(u8, @intCast(i)), address.ipv4.address[3]);
    try std.testing.expectError(error.OutOfMemory, collect(std.testing.failing_allocator, Many{}));
}
