//! Ready-to-use Linux I/O senders. Device senders can implement the core
//! sender/receiver contract directly, without using these request types.
const std = @import("std");
const linux = std.os.linux;
const fluent = @import("../execution/sender.zig");
const raw = @import("sender.zig");
const request = @import("request.zig");
const transfer = @import("operations/transfer.zig");

pub const protocol = @import("protocol.zig");
pub const Handle = request.Handle;
pub const current_offset = request.current_offset;
pub const Description = request.Description;
pub const Result = request.Result;
pub const For = @import("context_api.zig").For;

fn Op(comptime Context: type, comptime kind: request.Kind) type {
    return fluent.Sender(raw.Sender(Context, kind));
}

pub fn ReadSome(comptime Context: type) type {
    return Op(Context, .read);
}
pub fn WriteSome(comptime Context: type) type {
    return Op(Context, .write);
}
pub fn Recv(comptime Context: type) type {
    return Op(Context, .recv);
}
pub fn Send(comptime Context: type) type {
    return Op(Context, .send);
}
pub fn SleepFor(comptime Context: type) type {
    return Op(Context, .sleep);
}
pub fn OpenAt(comptime Context: type) type {
    return Op(Context, .open_at);
}
pub fn Close(comptime Context: type) type {
    return Op(Context, .close);
}
pub fn Fsync(comptime Context: type) type {
    return Op(Context, .fsync);
}
pub fn Accept(comptime Context: type) type {
    return Op(Context, .accept);
}
pub fn AcceptPeer(comptime Context: type) type {
    return Op(Context, .accept_peer);
}
pub fn RecvMsg(comptime Context: type) type {
    return Op(Context, .recvmsg);
}
pub fn SendMsg(comptime Context: type) type {
    return Op(Context, .sendmsg);
}
pub fn Shutdown(comptime Context: type) type {
    return Op(Context, .shutdown);
}
pub fn Statx(comptime Context: type) type {
    return Op(Context, .statx);
}
pub fn RenameAt(comptime Context: type) type {
    return Op(Context, .rename_at);
}
pub fn UnlinkAt(comptime Context: type) type {
    return Op(Context, .unlink_at);
}
pub fn Connect(comptime Context: type) type {
    return Op(Context, .connect);
}
pub fn ScheduleNop(comptime Context: type) type {
    return Op(Context, .nop);
}
pub fn ReadExact(comptime Context: type) type {
    return fluent.Sender(transfer.Transfer(Context, .read));
}
pub fn WriteAll(comptime Context: type) type {
    return fluent.Sender(transfer.Transfer(Context, .write));
}
pub fn RecvExact(comptime Context: type) type {
    return fluent.Sender(transfer.Transfer(Context, .recv));
}
pub fn SendAll(comptime Context: type) type {
    return fluent.Sender(transfer.Transfer(Context, .send));
}

pub const SleepUntil = @import("../time/root.zig").SleepUntil;
pub const sleepUntil = @import("../time/root.zig").sleepUntil;

pub fn readSome(context: anytype, fd: i32, buffer: []u8, offset: u64) ReadSome(@TypeOf(context)) {
    return raw.make(.read, context, .{ .read = .{ .fd = fd, .buffer = buffer, .offset = offset } });
}
pub fn writeSome(context: anytype, fd: i32, buffer: []const u8, offset: u64) WriteSome(@TypeOf(context)) {
    return raw.make(.write, context, .{ .write = .{ .fd = fd, .buffer = buffer, .offset = offset } });
}
pub fn recv(context: anytype, fd: i32, buffer: []u8, flags: u32) Recv(@TypeOf(context)) {
    return raw.make(.recv, context, .{ .recv = .{ .fd = fd, .buffer = buffer, .flags = flags } });
}
pub fn send(context: anytype, fd: i32, buffer: []const u8, flags: u32) Send(@TypeOf(context)) {
    return raw.make(.send, context, .{ .send = .{ .fd = fd, .buffer = buffer, .flags = flags } });
}
pub fn sleepFor(context: anytype, nanoseconds: u64) SleepFor(@TypeOf(context)) {
    return raw.make(.sleep, context, .{ .sleep = nanoseconds });
}
pub fn openAt(context: anytype, dir: i32, path: [:0]const u8, flags: u32, mode: u32) OpenAt(@TypeOf(context)) {
    return raw.make(.open_at, context, .{ .open_at = .{ .dir = dir, .path = path, .flags = flags, .mode = mode } });
}
pub fn close(context: anytype, fd: i32) Close(@TypeOf(context)) {
    return raw.make(.close, context, .{ .close = fd });
}
pub fn fsync(context: anytype, fd: i32) Fsync(@TypeOf(context)) {
    return raw.make(.fsync, context, .{ .fsync = fd });
}
pub fn accept(context: anytype, fd: i32, flags: u32) Accept(@TypeOf(context)) {
    return raw.make(.accept, context, .{ .accept = .{ .fd = fd, .flags = flags } });
}
pub fn acceptPeer(context: anytype, fd: i32, flags: u32, address: *linux.sockaddr, length: *linux.socklen_t) AcceptPeer(@TypeOf(context)) {
    return raw.make(.accept_peer, context, .{ .accept_peer = .{ .fd = fd, .flags = flags, .address = address, .length = length } });
}
pub fn recvmsg(context: anytype, fd: i32, msg: *linux.msghdr) RecvMsg(@TypeOf(context)) {
    return raw.make(.recvmsg, context, .{ .recvmsg = .{ .fd = fd, .msg = msg } });
}
pub fn sendmsg(context: anytype, fd: i32, msg: *const linux.msghdr_const) SendMsg(@TypeOf(context)) {
    return raw.make(.sendmsg, context, .{ .sendmsg = .{ .fd = fd, .msg = msg } });
}
pub fn shutdown(context: anytype, fd: i32, how: u32) Shutdown(@TypeOf(context)) {
    return raw.make(.shutdown, context, .{ .shutdown = .{ .fd = fd, .how = how } });
}
pub fn statx(context: anytype, dir: i32, path: [:0]const u8, flags: u32, mask: u32, output: *linux.Statx) Statx(@TypeOf(context)) {
    return raw.make(.statx, context, .{ .statx = .{ .dir = dir, .path = path, .flags = flags, .mask = mask, .output = output } });
}
pub fn renameAt(context: anytype, from_dir: i32, from: [:0]const u8, to_dir: i32, to: [:0]const u8, flags: u32) RenameAt(@TypeOf(context)) {
    return raw.make(.rename_at, context, .{ .rename_at = .{ .from_dir = from_dir, .from = from, .to_dir = to_dir, .to = to, .flags = flags } });
}
pub fn unlinkAt(context: anytype, dir: i32, path: [:0]const u8, flags: u32) UnlinkAt(@TypeOf(context)) {
    return raw.make(.unlink_at, context, .{ .unlink_at = .{ .dir = dir, .path = path, .flags = flags } });
}
pub fn connect(context: anytype, fd: i32, address: *const std.posix.sockaddr, length: std.posix.socklen_t) Connect(@TypeOf(context)) {
    return raw.make(.connect, context, .{ .connect = .{ .fd = fd, .address = address, .length = length } });
}
pub fn scheduleNop(context: anytype) ScheduleNop(@TypeOf(context)) {
    return raw.make(.nop, context, .nop);
}

pub const sendAll = transfer.sendAll;
pub const readExact = transfer.readExact;
pub const writeAll = transfer.writeAll;
pub const recvExact = transfer.recvExact;

pub const readable = @import("readiness.zig").readable;
pub const writable = @import("readiness.zig").writable;
pub const Readable = @import("readiness.zig").Readable;
pub const Writable = @import("readiness.zig").Writable;
pub const Poll = @import("readiness.zig").Poll;
pub const copy = @import("copy.zig").copy;
pub const Copy = @import("copy.zig").Copy;
pub const CopyOptions = @import("copy.zig").Options;
pub const Reader = @import("copy.zig").Reader;
pub const Writer = @import("copy.zig").Writer;
pub const Worker = @import("worker.zig");
pub const pipe = @import("pipe.zig");
