const std = @import("std");
const linux = std.os.linux;

pub const Endpoint = union(enum) {
    ipv4: struct { address: [4]u8, port: u16 },
    ipv6: struct { address: [16]u8, port: u16, scope_id: u32 = 0 },
    unix: Unix,

    pub const Unix = struct {
        bytes: [108]u8 = @splat(0),
        len: u8 = 0,

        pub fn path(self: *const Unix) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn parse(host: []const u8, port: u16) !Endpoint {
        if (std.Io.net.Ip4Address.parse(host, port)) |ip| {
            return .{ .ipv4 = .{ .address = ip.bytes, .port = port } };
        } else |_| {}
        const sep = std.mem.indexOfScalar(u8, host, '%');
        const ip = std.Io.net.Ip6Address.parse(if (sep) |i| host[0..i] else host, port) catch
            return error.InvalidAddress;
        const scope = if (sep) |i| std.fmt.parseInt(u32, host[i + 1 ..], 10) catch
            return error.InvalidAddress else 0;
        return .{ .ipv6 = .{ .address = ip.bytes, .port = port, .scope_id = scope } };
    }

    pub fn unixPath(path: []const u8) !Endpoint {
        if (path.len == 0 or path.len >= 108 or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidAddress;
        var value: Unix = .{ .len = @intCast(path.len) };
        @memcpy(value.bytes[0..path.len], path);
        return .{ .unix = value };
    }

    pub fn unixAbstract(name: []const u8) !Endpoint {
        if (name.len == 0 or name.len >= 108) return error.InvalidAddress;
        var value: Unix = .{ .len = @intCast(name.len + 1) };
        @memcpy(value.bytes[1..][0..name.len], name);
        return .{ .unix = value };
    }

    pub const Address = struct {
        storage: linux.sockaddr.storage = .{ .family = 0 },
        len: linux.socklen_t = @sizeOf(linux.sockaddr.storage),

        pub fn ptr(self: *Address) *linux.sockaddr {
            return @ptrCast(&self.storage);
        }
    };

    pub fn encode(self: Endpoint) !Address {
        var result: Address = .{};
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

    pub fn decode(raw: *const Address) !Endpoint {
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
