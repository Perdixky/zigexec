const std = @import("std");
const linux = std.os.linux;
const blocking = @import("../detail/blocking.zig");

const max_unix_path = @typeInfo(@FieldType(linux.sockaddr.un, "path")).array.len;

/// A concrete, resolved network address (IPv4, IPv6, or Unix domain socket).
pub const Address = union(enum) {
    ipv4: struct { address: [4]u8, port: u16 },
    ipv6: struct { address: [16]u8, port: u16, scope_id: u32 = 0 },
    unix: Unix,

    pub const Unix = struct {
        bytes: [max_unix_path]u8 = @splat(0),
        len: u8 = 0,

        pub fn path(self: *const Unix) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub const SockAddr = struct {
        storage: linux.sockaddr.storage = .{ .family = 0 },
        len: linux.socklen_t = @sizeOf(linux.sockaddr.storage),

        pub fn ptr(self: *@This()) *linux.sockaddr {
            return @ptrCast(&self.storage);
        }
    };

    pub fn parse(host: []const u8, port: u16) !Address {
        const net = std.Io.net;
        if (net.Ip4Address.parse(host, port)) |ip| {
            return .{ .ipv4 = .{ .address = ip.bytes, .port = ip.port } };
        } else |_| {}
        const split = std.mem.cutScalar(u8, host, '%');
        const literal = if (split) |parts| parts[0] else host;
        const ip = net.Ip6Address.parse(literal, port) catch return error.InvalidAddress;
        const scope_id = if (split) |parts| try resolveScope(parts[1]) else 0;
        return .{ .ipv6 = .{ .address = ip.bytes, .port = ip.port, .scope_id = scope_id } };
    }

    fn resolveScope(text: []const u8) !u32 {
        if (std.fmt.parseInt(u32, text, 10)) |index| return index else |_| {}
        if (text.len == 0 or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidAddress;
        const name = std.Io.net.Interface.Name.fromSlice(text) catch return error.InvalidAddress;
        const interface = name.resolve(blocking.io) catch return error.InvalidAddress;
        return interface.index;
    }

    pub fn unixPath(path: []const u8) !Address {
        if (path.len == 0 or path.len >= max_unix_path or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidAddress;
        var value: Unix = .{ .len = @intCast(path.len) };
        @memcpy(value.bytes[0..path.len], path);
        return .{ .unix = value };
    }

    pub fn unixAbstract(name: []const u8) !Address {
        if (name.len == 0 or name.len >= max_unix_path) return error.InvalidAddress;
        var value: Unix = .{ .len = @intCast(name.len + 1) };
        @memcpy(value.bytes[1..][0..name.len], name);
        return .{ .unix = value };
    }

    pub fn encode(self: Address) !SockAddr {
        var result: SockAddr = .{};
        switch (self) {
            .ipv4 => |ip| {
                const addr: *linux.sockaddr.in = @ptrCast(&result.storage);
                addr.* = .{ .port = std.mem.nativeToBig(u16, ip.port), .addr = @bitCast(ip.address) };
                result.len = @sizeOf(linux.sockaddr.in);
            },
            .ipv6 => |ip| {
                const addr: *linux.sockaddr.in6 = @ptrCast(&result.storage);
                addr.* = .{ .port = std.mem.nativeToBig(u16, ip.port), .addr = ip.address, .flowinfo = 0, .scope_id = ip.scope_id };
                result.len = @sizeOf(linux.sockaddr.in6);
            },
            .unix => |un| {
                const addr: *linux.sockaddr.un = @ptrCast(&result.storage);
                if (un.len == 0 or un.len > un.bytes.len) return error.InvalidAddress;
                const abstract = un.bytes[0] == 0;
                if (!abstract and (un.len == un.bytes.len or std.mem.indexOfScalar(u8, un.path(), 0) != null))
                    return error.InvalidAddress;
                addr.* = .{ .path = @splat(0) };
                @memcpy(addr.path[0..un.len], un.path());
                result.len = @offsetOf(linux.sockaddr.un, "path") + @as(u32, un.len) + @intFromBool(!abstract);
            },
        }
        return result;
    }

    pub fn decode(raw: *const SockAddr) !Address {
        switch (raw.storage.family) {
            linux.AF.INET => {
                if (raw.len < @sizeOf(linux.sockaddr.in)) return error.InvalidAddress;
                const a: *const linux.sockaddr.in = @ptrCast(&raw.storage);
                return .{ .ipv4 = .{ .address = @bitCast(a.addr), .port = std.mem.bigToNative(u16, a.port) } };
            },
            linux.AF.INET6 => {
                if (raw.len < @sizeOf(linux.sockaddr.in6)) return error.InvalidAddress;
                const a: *const linux.sockaddr.in6 = @ptrCast(&raw.storage);
                return .{ .ipv6 = .{ .address = a.addr, .port = std.mem.bigToNative(u16, a.port), .scope_id = a.scope_id } };
            },
            linux.AF.UNIX => {
                const a: *const linux.sockaddr.un = @ptrCast(&raw.storage);
                const size = @min(raw.len -| @offsetOf(linux.sockaddr.un, "path"), a.path.len);
                var result: Unix = .{};
                if (size != 0) {
                    const bytes = a.path[0..size];
                    const name = if (bytes[0] == 0) bytes else bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
                    @memcpy(result.bytes[0..name.len], name);
                    result.len = @intCast(name.len);
                }
                return .{ .unix = result };
            },
            else => return error.AddressFamilyNotSupported,
        }
    }
};

/// A hostname or a concrete address. Names are stored by value so a lazy request
/// retains its original service identity after resolution.
pub const Endpoint = union(enum) {
    address: Address,
    name: Host,

    pub const Host = struct {
        bytes: [253]u8 = @splat(0),
        len: u8,
        port: u16,

        pub fn hostname(self: *const Host) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn host(name: []const u8, port: u16) !Endpoint {
        if (Address.parse(name, port)) |address| return .{ .address = address } else |_| {}
        _ = try std.Io.net.HostName.init(name);
        if (name.len > @sizeOf(@FieldType(Host, "bytes"))) return error.InvalidAddress;
        var value: Host = .{ .len = @intCast(name.len), .port = port };
        @memcpy(value.bytes[0..name.len], name);
        return .{ .name = value };
    }

    pub fn ip4(address: [4]u8, port: u16) Endpoint {
        return .{ .address = .{ .ipv4 = .{ .address = address, .port = port } } };
    }

    pub fn ip6(address: [16]u8, port: u16, scope_id: u32) Endpoint {
        return .{ .address = .{ .ipv6 = .{ .address = address, .port = port, .scope_id = scope_id } } };
    }

    pub fn parse(address: []const u8, port: u16) !Endpoint {
        return .{ .address = try Address.parse(address, port) };
    }

    pub fn unixPath(path: []const u8) !Endpoint {
        return .{ .address = try Address.unixPath(path) };
    }

    pub fn unixAbstract(name: []const u8) !Endpoint {
        return .{ .address = try Address.unixAbstract(name) };
    }
};
