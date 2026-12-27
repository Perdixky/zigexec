const std = @import("std");
const ex = @import("../root.zig");
const io = @import("root.zig");

pub const Options = struct { max_bytes: ?u64 = null };

pub fn Reader(comptime Context: type) type {
    return struct {
        context: Context,
        fd: i32,
        pub const ReadSome = io.ReadSome(Context);
        pub fn readSome(self: @This(), buffer: []u8) ReadSome {
            return io.readSome(self.context, self.fd, buffer, io.current_offset);
        }
    };
}

pub fn Writer(comptime Context: type) type {
    return struct {
        context: Context,
        fd: i32,
        pub const WriteAll = io.WriteAll(Context);
        pub fn writeAll(self: @This(), buffer: []const u8) WriteAll {
            return io.writeAll(self.context, self.fd, buffer, io.current_offset);
        }
    };
}

// The outer letValue owns the counter for one copy, including all its rounds.
fn Transfer(comptime Source: type, comptime Destination: type) type {
    return struct {
        reader: Source,
        writer: Destination,
        scratch: []u8,
        limit: u64,
        completed: u64 = 0,
        chunk: usize = 0,

        const Self = @This();
        const Read = @TypeOf(@as(Source, undefined).readSome(undefined));
        const Write = @TypeOf(@as(Destination, undefined).writeAll(undefined));
        const ReadChoice = union(enum) { limit: ex.Just(.{usize}), read: Read };
        const WriteChoice = union(enum) {
            eof: ex.Just(.{}),
            write: ex.UnlessStopRequested.LetValue(writeAll, .{*Self}).Then(written, .{*Self}),
        };
        const Round = ex.SequenceLast(.{
            ex.Just(.{}).LetValue(read, .{*Self}).Then(remember, .{*Self}),
            ex.Just(.{}).LetValue(write, .{*Self}),
            ex.Just(.{}).Then(done, .{*Self}),
        });

        pub fn call(self: *Self) Round.RepeatUntil.Then(total, .{*Self}) {
            self.completed = 0;
            // sequenceLast reuses one operation slot. Keeping the loop test
            // last retires both I/O operations before repeat sees the result.
            return ex.sequenceLast(.{
                ex.just(.{}).letValue(read, .{self}).then(remember, .{self}),
                ex.just(.{}).letValue(write, .{self}),
                ex.just(.{}).then(done, .{self}),
            }).repeatUntil().then(total, .{self});
        }

        fn length(self: *Self) usize {
            return @intCast(@min(self.scratch.len, self.limit - self.completed, std.math.maxInt(u32)));
        }

        fn read(self: *Self) !ex.VariantSender(ReadChoice) {
            if (self.scratch.len == 0) return error.EmptyScratch;
            const n = self.length();
            if (n == 0) return ex.variantSender(ReadChoice{ .limit = ex.just(@as(usize, 0)) });
            return ex.variantSender(ReadChoice{ .read = self.reader.readSome(self.scratch[0..n]) });
        }

        fn remember(self: *Self, n: usize) !void {
            if (n > self.length()) return error.InvalidReadCount;
            self.chunk = n;
        }

        fn write(self: *Self) ex.VariantSender(WriteChoice) {
            if (self.chunk == 0) return ex.variantSender(WriteChoice{ .eof = ex.just(.{}) });
            return ex.variantSender(WriteChoice{
                .write = ex.unlessStopRequested().letValue(writeAll, .{self}).then(written, .{self}),
            });
        }

        fn writeAll(self: *Self) Write {
            return self.writer.writeAll(self.scratch[0..self.chunk]);
        }

        fn written(self: *Self, n: usize) !void {
            if (n != self.chunk) return error.ShortWrite;
            self.completed += n;
        }

        fn done(self: *Self) bool {
            return self.chunk == 0;
        }

        fn total(self: *Self) u64 {
            return self.completed;
        }
    };
}

pub fn Copy(comptime Source: type, comptime Destination: type) type {
    return ex.Just(.{}).LetValue(Transfer(Source, Destination), .{});
}

pub fn copy(reader: anytype, writer: anytype, scratch: []u8, options: Options) Copy(@TypeOf(reader), @TypeOf(writer)) {
    return ex.just(.{}).letValue(Transfer(@TypeOf(reader), @TypeOf(writer)), .{
        .reader = reader,
        .writer = writer,
        .scratch = scratch,
        .limit = options.max_bytes orelse std.math.maxInt(u64),
    });
}
