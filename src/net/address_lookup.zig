const std = @import("std");
const Address = @import("endpoint.zig").Address;
const HostName = std.Io.net.HostName;

pub fn lookup(allocator: std.mem.Allocator, hostname: HostName, port: u16) ![]Address {
    var host_buffer: [HostName.max_len + 1]u8 = undefined;
    @memcpy(host_buffer[0..hostname.bytes.len], hostname.bytes);
    host_buffer[hostname.bytes.len] = 0;
    var service_buffer: [6]u8 = undefined;
    const service = std.fmt.bufPrint(&service_buffer, "{d}\x00", .{port}) catch unreachable;
    const hints: std.c.addrinfo = std.mem.zeroInit(std.c.addrinfo, .{
        .flags = .{ .NUMERICSERV = true },
        .family = std.os.linux.AF.UNSPEC,
        // Address candidates are shared by stream and datagram. Specifying
        // one socket type prevents duplicate results for each protocol.
        .socktype = std.os.linux.SOCK.STREAM,
    });
    var result: ?*std.c.addrinfo = null;
    switch (std.c.getaddrinfo(host_buffer[0..hostname.bytes.len :0].ptr, service[0 .. service.len - 1 :0].ptr, &hints, &result)) {
        .NONAME, .NODATA => return error.NoAddressReturned,
        .MEMORY => return error.OutOfMemory,
        else => |status| if (@backingInt(status) != 0) return error.AddressResolutionFailed,
    }
    const first = result orelse return error.NoAddressReturned;
    defer std.c.freeaddrinfo(first);
    return collect(allocator, first);
}

fn collect(allocator: std.mem.Allocator, first: *const std.c.addrinfo) ![]Address {
    var addresses: std.ArrayList(Address) = .empty;
    defer addresses.deinit(allocator);
    var current: ?*const std.c.addrinfo = first;
    while (current) |entry| : (current = entry.next) {
        if (entry.family != std.os.linux.AF.INET and entry.family != std.os.linux.AF.INET6) continue;
        const sockaddr = entry.addr orelse continue;
        var raw: Address.SockAddr = .{ .len = entry.addrlen };
        const storage = std.mem.asBytes(&raw.storage);
        if (raw.len > storage.len or raw.len < @sizeOf(@FieldType(std.os.linux.sockaddr.storage, "family"))) continue;
        @memcpy(storage[0..raw.len], @as([*]const u8, @ptrCast(sockaddr))[0..raw.len]);
        try addresses.append(allocator, try Address.decode(&raw));
    }
    if (addresses.items.len == 0) return error.NoAddressReturned;
    return addresses.toOwnedSlice(allocator);
}

test "resolver retains a list longer than sixteen entries and releases failed allocations" {
    const linux = std.os.linux;
    var addr: [33]linux.sockaddr.in = undefined;
    var records: [addr.len]std.c.addrinfo = undefined;
    for (&addr, &records, 0..) |*raw, *record, i| {
        raw.* = .{ .port = std.mem.nativeToBig(u16, 42), .addr = @bitCast([4]u8{ 127, 0, 0, @intCast(i) }) };
        record.* = std.mem.zeroInit(std.c.addrinfo, .{
            .family = linux.AF.INET,
            .addrlen = @sizeOf(linux.sockaddr.in),
            .addr = @as(*std.c.sockaddr, @ptrCast(raw)),
            .next = if (i + 1 < addr.len) &records[i + 1] else null,
        });
    }
    const allocator = std.testing.allocator;
    const addresses = try collect(allocator, &records[0]);
    defer allocator.free(addresses);
    try std.testing.expectEqual(addr.len, addresses.len);
    for (addresses, 0..) |address, i|
        try std.testing.expectEqual(@as(u8, @intCast(i)), address.ipv4.address[3]);
    try std.testing.checkAllAllocationFailures(allocator, checkCollection, .{&records[0]});
}

fn checkCollection(allocator: std.mem.Allocator, records: *const std.c.addrinfo) !void {
    const addresses = try collect(allocator, records);
    allocator.free(addresses);
}
