const std = @import("std");
const linux = std.os.linux;
const Request = @import("request.zig");
const Description = @import("../../io/request.zig").Description;

pub fn opcode(description: Description) linux.IORING_OP {
    return switch (description) {
        .nop => .NOP,
        .read => .READ,
        .write => .WRITE,
        .recv => .RECV,
        .send => .SEND,
        .open_at => .OPENAT,
        .close => .CLOSE,
        .fsync => .FSYNC,
        .accept, .accept_peer => .ACCEPT,
        .recvmsg => .RECVMSG,
        .sendmsg => .SENDMSG,
        .shutdown => .SHUTDOWN,
        .poll => .POLL_ADD,
        .statx => .STATX,
        .rename_at => .RENAMEAT,
        .unlink_at => .UNLINKAT,
        .connect => .CONNECT,
        .sleep, .sleep_until => .TIMEOUT,
    };
}

pub fn validate(request: *const Request) !void {
    if (request.selection != null and
        (request.description != .recv or request.description.recv.buffer.len != 0))
        return error.InvalidBufferSelection;
    const length = switch (request.description) {
        .read => |args| args.buffer.len,
        .write => |args| args.buffer.len,
        .recv => |args| args.buffer.len,
        .send => |args| args.buffer.len,
        else => 0,
    };
    if (length > std.math.maxInt(u32)) return error.InvalidBufferLength;
}

fn useFixedFile(sqe: *linux.io_uring_sqe, index: ?u16) void {
    if (index) |slot| {
        sqe.fd = slot;
        sqe.flags |= linux.IOSQE_FIXED_FILE;
    }
}

pub fn prepare(sqe: *linux.io_uring_sqe, request: *Request) void {
    switch (request.description) {
        .nop => sqe.prep_nop(),
        .read => |args| sqe.prep_read(args.fd, args.buffer, args.offset),
        .write => |args| sqe.prep_write(args.fd, args.buffer, args.offset),
        .recv => |args| {
            if (request.selection) |selection| {
                sqe.prep_rw(.RECV, args.fd, 0, 0, 0);
                sqe.rw_flags = args.flags;
                sqe.flags |= linux.IOSQE_BUFFER_SELECT;
                sqe.buf_index = selection.group;
                if (selection.multishot) sqe.ioprio |= linux.IORING_RECV_MULTISHOT;
            } else sqe.prep_recv(args.fd, args.buffer, args.flags);
            useFixedFile(sqe, args.fixed_file);
        },
        // MSG_NOSIGNAL makes broken peers report errors without killing the process.
        .send => |args| {
            sqe.prep_send(args.fd, args.buffer, args.flags | linux.MSG.NOSIGNAL);
            useFixedFile(sqe, args.fixed_file);
        },
        .open_at => |args| sqe.prep_openat(args.dir, args.path.ptr, @bitCast(args.flags), args.mode),
        .close => |fd| sqe.prep_close(fd),
        .fsync => |fd| sqe.prep_fsync(fd, 0),
        .accept => |args| {
            sqe.prep_accept(args.fd, null, null, args.flags);
            useFixedFile(sqe, args.fixed_file);
        },
        .accept_peer => |a| sqe.prep_accept(a.fd, a.address, a.length, a.flags),
        .recvmsg => |a| sqe.prep_recvmsg(a.fd, a.msg, 0),
        .sendmsg => |a| sqe.prep_sendmsg(a.fd, a.msg, linux.MSG.NOSIGNAL),
        .shutdown => |a| sqe.prep_shutdown(a.fd, a.how),
        .poll => |a| sqe.prep_poll_add(a.fd, a.events),
        .statx => |a| sqe.prep_statx(a.dir, a.path.ptr, a.flags, @bitCast(a.mask), a.output),
        .rename_at => |a| sqe.prep_renameat(a.from_dir, a.from.ptr, a.to_dir, a.to.ptr, a.flags),
        .unlink_at => |a| sqe.prep_unlinkat(a.dir, a.path.ptr, a.flags),
        .connect => |args| sqe.prep_connect(args.fd, args.address, args.length),
        .sleep, .sleep_until => |ns| {
            request.scratch = .{ .timeout = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) } };
            sqe.prep_timeout(&request.scratch.timeout, 0, if (request.description == .sleep_until) linux.IORING_TIMEOUT_ABS else 0);
        },
    }
    // Low bit is reserved for the cancellation CQE referring to the same request.
    std.safety.assert(@intFromPtr(request) & 1 == 0);
    sqe.user_data = @intFromPtr(request);
}
