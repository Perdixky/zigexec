//! Borrowed, position-aware file and directory operations.
const std = @import("std");
const fluent = @import("../execution/sender.zig");
const io = @import("../io/root.zig");
const FromPull = @import("../pipeline/source.zig").FromPull;
const linux = std.os.linux;
const os = @import("../os/linux.zig");
const res = @import("../io/resource.zig");
const prep = @import("../io/prepared.zig");
const Guarded = @import("../io/guarded_source.zig").Guarded;
pub const cwd = linux.AT.FDCWD;

pub const OpenOptions = struct { flags: linux.O = .{}, mode: linux.mode_t = 0 };
pub const StatOptions = struct { flags: u32 = 0, mask: linux.STATX = linux.STATX.BASIC_STATS };
pub const Metadata = linux.Statx;

pub fn File(comptime C: type) type {
    return res.Owner(FileView(C), C);
}
pub fn Dir(comptime C: type) type {
    return res.Owner(DirView(C), C);
}

pub fn FileView(comptime C: type) type {
    return struct {
        pub const borrowed_result = true;
        context: C,
        fd: i32,
        control: ?*res.Control = null,
        const Self = @This();
        pub const ReadSome = fluent.Sender(res.Guard(io.ReadSome(C)));
        pub const WriteSome = fluent.Sender(res.Guard(io.WriteSome(C)));
        pub const ReadExact = fluent.Sender(res.Guard(io.ReadExact(C)));
        pub const WriteAll = fluent.Sender(res.Guard(io.WriteAll(C)));
        pub const ReadAt = ReadSome;
        pub const WriteAt = WriteSome;
        pub const ReadExactAt = ReadExact;
        pub const WriteAllAt = WriteAll;
        pub const Fsync = fluent.Sender(res.Guard(io.Fsync(C)));
        pub const Readable = fluent.Sender(res.Guard(io.Readable(C)));
        pub const Writable = fluent.Sender(res.Guard(io.Writable(C)));

        pub fn readAt(self: Self, data: []u8, offset: u64) ReadAt {
            return res.guard(self.control, io.readSome(self.context, self.fd, data, offset));
        }
        pub fn writeAt(self: Self, data: []const u8, offset: u64) WriteAt {
            return res.guard(self.control, io.writeSome(self.context, self.fd, data, offset));
        }
        pub fn readExactAt(self: Self, data: []u8, offset: u64) ReadExactAt {
            return res.guard(self.control, io.readExact(self.context, self.fd, data, offset));
        }
        pub fn writeAllAt(self: Self, data: []const u8, offset: u64) WriteAllAt {
            return res.guard(self.control, io.writeAll(self.context, self.fd, data, offset));
        }
        pub fn readSome(self: Self, data: []u8) ReadSome {
            return self.readAt(data, io.current_offset);
        }
        pub fn writeSome(self: Self, data: []const u8) WriteSome {
            return self.writeAt(data, io.current_offset);
        }
        pub fn readExact(self: Self, data: []u8) ReadExact {
            return self.readExactAt(data, io.current_offset);
        }
        pub fn writeAll(self: Self, data: []const u8) WriteAll {
            return self.writeAllAt(data, io.current_offset);
        }
        pub fn fsync(self: Self) Fsync {
            return res.guard(self.control, io.fsync(self.context, self.fd));
        }
        pub fn readable(self: Self) Readable {
            return res.guard(self.control, io.readable(self.context, self.fd));
        }
        pub fn writable(self: Self) Writable {
            return res.guard(self.control, io.writable(self.context, self.fd));
        }
    };
}

fn Associate(comptime C: type) type {
    return struct {
        context: C,
        pub fn call(self: @This(), fd: i32) res.Acquired(C, void) {
            return .{ .fd = fd, .context = self.context, .meta = {} };
        }
    };
}

fn directoryFd(dir: anytype) i32 {
    return if (@typeInfo(@TypeOf(dir)) == .@"struct") dir.fd else dir;
}

fn directoryControl(dir: anytype) ?*res.Control {
    return if (@typeInfo(@TypeOf(dir)) == .@"struct") dir.control else null;
}

fn OpenLeaf(comptime C: type) type {
    return fluent.Sender(res.Guard(io.OpenAt(C).Then(Associate(C), .{})));
}

fn openLeaf(context: anytype, dir: anytype, path: [:0]const u8, options: OpenOptions) OpenLeaf(@TypeOf(context)) {
    const C = @TypeOf(context);
    var flags = options.flags;
    flags.CLOEXEC = true;
    const sender = io.openAt(context, directoryFd(dir), path, @bitCast(flags), options.mode).then(Associate(C), .{context});
    return res.guard(directoryControl(dir), sender);
}

/// Resource-owning sender yielding a borrowed FileView; closes asynchronously on cleanup.
pub fn Open(comptime C: type) type {
    return fluent.Sender(res.Owned(C, FileView(C), OpenLeaf(C)));
}
pub fn open(context: anytype, dir: anytype, path: [:0]const u8, options: OpenOptions) Open(@TypeOf(context)) {
    const C = @TypeOf(context);
    return res.owned(C, FileView(C), openLeaf(context, dir, path, options));
}
/// Resource-owning sender yielding a borrowed DirView; closes asynchronously on cleanup.
pub fn OpenDir(comptime C: type) type {
    return fluent.Sender(res.Owned(C, DirView(C), OpenLeaf(C)));
}
pub fn openDir(context: anytype, dir: anytype, path: [:0]const u8) OpenDir(@TypeOf(context)) {
    const C = @TypeOf(context);
    return res.owned(C, DirView(C), openLeaf(context, dir, path, .{ .flags = .{ .DIRECTORY = true } }));
}
/// Escape hatch yielding a one-shot Ticket for transferring ownership to an external fs.File(C).
pub fn OpenFile(comptime C: type) type {
    return fluent.Sender(res.Expose(C, FileView(C), void, OpenLeaf(C)));
}
pub fn openFile(context: anytype, dir: anytype, path: [:0]const u8, options: OpenOptions) OpenFile(@TypeOf(context)) {
    const C = @TypeOf(context);
    return res.expose(C, FileView(C), void, openLeaf(context, dir, path, options));
}

const Stat = struct {
    fd: i32,
    path: [:0]const u8,
    options: StatOptions,
    pub const State = Metadata;
    pub const Values = @Tuple(&.{Metadata});
    pub fn prepare(self: @This(), state: *State) !io.Description {
        return .{ .statx = .{ .dir = self.fd, .path = self.path, .flags = self.options.flags, .mask = @bitCast(self.options.mask), .output = state } };
    }
    pub fn decode(_: @This(), state: *State, _: @Tuple(&.{})) !Values {
        return .{state.*};
    }
};

pub const Entry = struct { inode: u64, kind: u8, name: []const u8 };
pub const EntriesOptions = struct {
    worker: *io.Worker,
    /// Holds at least one complete maximum-length Linux directory record.
    scratch: []u8,
};

fn Directory(comptime C: type) type {
    return struct {
        dir: DirView(C),
        options: EntriesOptions,
        cursor: usize = 0,
        count: usize = 0,
        const Self = @This();
        const Next = struct {
            producer: *Self,
            pub const Values = @Tuple(&.{?Entry});

            pub fn run(self: @This()) !Values {
                const p = self.producer;
                if (p.cursor == p.count) {
                    const scratch = p.options.scratch;
                    if (scratch.len < 280 or scratch.len > std.math.maxInt(i32)) return error.InvalidBufferLength;
                    while (true) {
                        p.count = os.checked(linux.getdents64(p.dir.fd, scratch.ptr, @intCast(scratch.len))) catch |err| {
                            if (err == error.Interrupted) continue;
                            return err;
                        };
                        break;
                    }
                    p.cursor = 0;
                    if (p.count == 0) return .{null};
                }
                const bytes = p.options.scratch[p.cursor..p.count];
                const name_offset = @offsetOf(linux.dirent64, "name");
                if (bytes.len <= name_offset) return error.InvalidDirectoryEntry;
                const endian = @import("builtin").cpu.arch.endian();
                const length_offset = @offsetOf(linux.dirent64, "reclen");
                const len = std.mem.readInt(u16, bytes[length_offset..][0..@sizeOf(u16)], endian);
                if (len <= name_offset or len > bytes.len) return error.InvalidDirectoryEntry;
                p.cursor += len;
                const path = bytes[name_offset..len];
                const end = std.mem.indexOfScalar(u8, path, 0) orelse return error.InvalidDirectoryEntry;
                return .{.{ .inode = std.mem.readInt(u64, bytes[0..@sizeOf(u64)], endian), .kind = bytes[@offsetOf(linux.dirent64, "type")], .name = path[0..end] }};
            }
        };

        pub fn pull(self: *Self) io.Worker.Job(Next) {
            const worker = if (self.cursor == self.count) self.options.worker else null;
            return io.Worker.job(worker, Next{ .producer = self });
        }
    };
}

pub fn DirView(comptime C: type) type {
    return struct {
        pub const borrowed_result = true;
        context: C,
        fd: i32,
        control: ?*res.Control = null,
        const Self = @This();

        pub const StatAt = fluent.Sender(res.Guard(fluent.Sender(prep.Prepared(C, .statx, Stat))));
        pub const RenameAt = fluent.Sender(res.Guard(fluent.Sender(res.Guard(io.RenameAt(C)))));
        pub const UnlinkAt = fluent.Sender(res.Guard(io.UnlinkAt(C)));
        pub const Fsync = FileView(C).Fsync;
        pub const Entries = Guarded(FromPull(Directory(C)));

        pub fn statAt(self: Self, path: [:0]const u8, options: StatOptions) StatAt {
            return res.guard(self.control, prep.make(.statx, self.context, Stat{ .fd = self.fd, .path = path, .options = options }));
        }
        pub fn renameAt(self: Self, path: [:0]const u8, destination: Self, new_path: [:0]const u8, flags: u32) RenameAt {
            const sender = io.renameAt(self.context, self.fd, path, destination.fd, new_path, flags);
            return res.guard(self.control, res.guard(destination.control, sender));
        }
        pub fn unlinkAt(self: Self, path: [:0]const u8, flags: u32) UnlinkAt {
            return res.guard(self.control, io.unlinkAt(self.context, self.fd, path, flags));
        }
        pub fn fsync(self: Self) Fsync {
            return res.guard(self.control, io.fsync(self.context, self.fd));
        }
        pub fn entries(self: Self, options: EntriesOptions) Entries {
            return .{ .source = .{ .producer = .{ .dir = self, .options = options } }, .control = self.control };
        }
    };
}
