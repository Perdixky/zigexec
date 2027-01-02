//! Linux I/O descriptions. All memory and handles are borrowed
//! until completion; reads/writes may be short, and zero-byte reads indicate EOF.
const std = @import("std");
const linux = std.os.linux;

pub const Handle = i32;
pub const current_offset = std.math.maxInt(u64);

pub const Kind = enum {
    nop,
    read,
    write,
    recv,
    send,
    sleep,
    open_at,
    close,
    fsync,
    accept,
    accept_peer,
    recvmsg,
    sendmsg,
    shutdown,
    poll,
    statx,
    rename_at,
    unlink_at,
    connect,
    sleep_until,
};

/// A non-null fixed_file selects a registered slot on this request's
/// io_uring. Its owner must hold the slot through completion and cancellation.
pub const Description = union(Kind) {
    nop,
    read: struct { fd: Handle, buffer: []u8, offset: u64 },
    write: struct { fd: Handle, buffer: []const u8, offset: u64 },
    recv: struct { fd: Handle, buffer: []u8, flags: u32, fixed_file: ?u16 = null },
    send: struct { fd: Handle, buffer: []const u8, flags: u32, fixed_file: ?u16 = null },
    sleep: u64, // relative monotonic nanoseconds
    open_at: struct { dir: Handle, path: [:0]const u8, flags: u32, mode: u32 },
    close: Handle,
    fsync: Handle,
    accept: struct { fd: Handle, flags: u32, fixed_file: ?u16 = null },
    accept_peer: struct { fd: Handle, flags: u32, address: *linux.sockaddr, length: *linux.socklen_t },
    recvmsg: struct { fd: Handle, msg: *linux.msghdr },
    sendmsg: struct { fd: Handle, msg: *const linux.msghdr_const },
    shutdown: struct { fd: Handle, how: u32 },
    poll: struct { fd: Handle, events: u32 },
    statx: struct { dir: Handle, path: [:0]const u8, flags: u32, mask: u32, output: *linux.Statx },
    rename_at: struct { from_dir: Handle, from: [:0]const u8, to_dir: Handle, to: [:0]const u8, flags: u32 },
    unlink_at: struct { dir: Handle, path: [:0]const u8, flags: u32 },
    connect: struct { fd: Handle, address: *const std.posix.sockaddr, length: std.posix.socklen_t },
    sleep_until: u64,
};

pub const Result = union(enum) { value: usize, err: anyerror, stopped };

pub fn Values(comptime kind: Kind) type {
    return switch (kind) {
        .read, .write, .recv, .send, .recvmsg, .sendmsg, .poll => @Tuple(&.{usize}),
        .open_at, .accept, .accept_peer => @Tuple(&.{Handle}),
        else => @Tuple(&.{}),
    };
}

pub fn decodeValue(comptime kind: Kind, value: usize) Values(kind) {
    return switch (kind) {
        .read, .write, .recv, .send, .recvmsg, .sendmsg, .poll => .{value},
        .open_at, .accept, .accept_peer => .{@as(Handle, @intCast(value))},
        else => .{},
    };
}
