//! Pure framing/decoding state machine decoupled from socket, TLS, and io_uring
//! I/O scheduling. Supports two-phase decode + commit, direct chunk decoding,
//! partial fragment delivery, and caller-provided output buffers.
const std = @import("std");
const contract = @import("protocol.zig");
const framing = @import("framing.zig");
const message = @import("message.zig");

pub fn FrameCursor(comptime F: type) type {
    return struct {
        decoder: contract.Decoder(F) = .{},
        buffer: std.ArrayList(u8) = .empty,
        offset: usize = 0,
        eof: bool = false,
        message_id: u64 = 0,
        fragmenting: bool = false,

        const Self = @This();
        pub const Frame = message.Message(contract.Metadata(F));

        pub const CommitToken = struct {
            decoder: contract.Decoder(F),
            count: usize,
            end: bool,
            direct: bool,
        };

        pub const Step = union(enum) {
            frame: struct {
                message: Frame,
                commit: CommitToken,
            },
            need_input: usize,
            eof,
        };

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.buffer.deinit(allocator);
        }

        pub fn input(self: *Self) []u8 {
            return self.buffer.items[self.offset..];
        }

        fn compact(self: *Self, needed: usize) void {
            const pending = self.input();
            if (self.offset != 0 and self.buffer.capacity - self.buffer.items.len < needed) {
                std.mem.copyForwards(u8, self.buffer.items[0..pending.len], pending);
                self.buffer.items.len = pending.len;
                self.offset = 0;
            }
        }

        pub fn appendSpace(self: *Self, allocator: std.mem.Allocator, additional: usize) ![]u8 {
            self.compact(additional);
            try self.buffer.ensureUnusedCapacity(allocator, additional);
            return self.buffer.unusedCapacitySlice()[0..additional];
        }

        pub fn readSpace(self: *Self, allocator: std.mem.Allocator, desired: usize) ![]u8 {
            self.compact(desired);
            const available = self.buffer.capacity - self.buffer.items.len;
            // Avoid doubling the receive buffer when plenty of free space remains after compaction.
            if (self.buffer.capacity >= desired and available >= @min(desired, 4096)) {
                return self.buffer.unusedCapacitySlice()[0..@min(desired, available)];
            }
            try self.buffer.ensureUnusedCapacity(allocator, desired);
            return self.buffer.unusedCapacitySlice()[0..desired];
        }

        pub fn advanceFrame(self: *Self, end: bool) void {
            self.fragmenting = !end;
            if (end) self.message_id +%= 1;
        }

        pub fn commit(self: *Self, token: CommitToken, chunk: ?*[]const u8) void {
            self.decoder = token.decoder;
            if (token.direct) {
                chunk.?.* = chunk.?.*[token.count..];
                self.advanceFrame(token.end);
            } else {
                self.offset += token.count;
                self.advanceFrame(token.end);
                if (self.offset == self.buffer.items.len) {
                    self.buffer.items.len = 0;
                    self.offset = 0;
                }
            }
        }

        pub fn effectiveConfig(config: F, storage: ?[]u8) !F {
            var cfg = config;
            if (F == framing.ByteStream) if (storage) |buf| {
                if (buf.len == 0) return error.MessageBufferTooSmall;
                cfg.chunk_bytes = @intCast(@min(cfg.chunk_bytes, buf.len));
            };
            return cfg;
        }

        /// Decode the next frame without advancing cursor state until `commit()`
        /// is called with the returned `CommitToken`.
        pub fn step(
            self: *Self,
            config: F,
            options: message.ReceiveOptions,
            storage: ?[]u8,
            chunk: ?[]const u8,
        ) !Step {
            var decoder = self.decoder;
            const pending = self.input();
            const direct = chunk != null and pending.len == 0;
            const bytes = if (direct) chunk.? else pending;
            const partial = options.partial or self.fragmenting;
            const cfg = try effectiveConfig(config, storage);
            const capacity = if (storage) |buf| buf.len else std.math.maxInt(usize);
            const decode_options: framing.DecodeOptions = .{ .max_fragment = if (partial) capacity else null };
            const progress = try decoder.decode(cfg, bytes, decode_options);
            switch (progress) {
                .message => |item| {
                    if (item.consumed > bytes.len or (item.consumed == 0 and !self.fragmenting))
                        return error.FramerNoProgress;
                    var frame: Frame = .{ .payload = item.payload, .metadata = item.metadata };
                    if (F == framing.ByteStream) frame.context.end_of_message = false;
                    if ((!item.end_of_message or self.fragmenting) and item.payload.len != 0) {
                        frame.context.message_id = self.message_id;
                        frame.context.end_of_message = item.end_of_message;
                    }
                    if (storage) |buf| {
                        if (frame.payload.len > buf.len) return error.MessageBufferTooSmall;
                        @memcpy(buf[0..frame.payload.len], frame.payload);
                        frame.payload = buf[0..frame.payload.len];
                    }
                    return .{
                        .frame = .{
                            .message = frame,
                            .commit = .{
                                .decoder = decoder,
                                .count = item.consumed,
                                .end = item.end_of_message,
                                .direct = direct,
                            },
                        },
                    };
                },
                .need_input => |needed| {
                    if (chunk == null and self.eof) {
                        try decoder.eof(bytes.len);
                        return .eof;
                    }
                    return .{ .need_input = needed };
                },
            }
        }

        /// Spill the needed prefix of an external chunk into the cursor's
        /// internal buffer so decoding can resume. Returns `false` when the
        /// chunk has no bytes left to spill.
        pub fn spillChunk(self: *Self, allocator: std.mem.Allocator, config: F, chunk: *[]const u8, needed: usize) !bool {
            const pending = self.input();
            const direct = pending.len == 0;
            if (chunk.len == 0) return false;
            const budget = config.limit() -| pending.len;
            const raw_count = if (direct) chunk.len else @min(needed, chunk.len);
            const count = @min(raw_count, budget);
            if (count == 0) return error.FramerNoProgress;
            const output = try self.appendSpace(allocator, count);
            @memcpy(output, chunk.*[0..count]);
            self.buffer.items.len += count;
            chunk.* = chunk.*[count..];
            return true;
        }

        /// Compute how many bytes the transport should read into the buffer.
        pub fn nextReadSize(self: *Self, config: F, storage: ?[]u8) !usize {
            const cfg = try effectiveConfig(config, storage);
            const size = @min(cfg.readSize(), cfg.limit() -| self.input().len);
            if (size == 0) return error.FramerNoProgress;
            return size;
        }
    };
}

test "FrameCursor decodes split frames, batched frames, uncommitted reads, fragments, buffer limits, and EOF" {
    const t = std.testing;
    const F = framing.LengthPrefixed;
    const config = framing.lengthPrefixed(.{ .max_message_bytes = 64 });

    // 1. Frame split across 1-byte chunks
    {
        var cursor: FrameCursor(F) = .{};
        defer cursor.deinit(t.allocator);

        const header = try config.encode(5);
        const hb = header.bytes();
        var wire: [16]u8 = undefined;
        @memcpy(wire[0..hb.len], hb);
        @memcpy(wire[hb.len .. hb.len + 5], "hello");
        const full = wire[0 .. hb.len + 5];

        var decoded_msg: ?[]const u8 = null;
        for (full) |byte| {
            var chunk: []const u8 = &.{byte};
            while (true) {
                switch (try cursor.step(config, .{}, null, chunk)) {
                    .frame => |f| {
                        decoded_msg = f.message.payload;
                        cursor.commit(f.commit, &chunk);
                        break;
                    },
                    .need_input => |needed| {
                        if (!try cursor.spillChunk(t.allocator, config, &chunk, needed)) break;
                    },
                    .eof => unreachable,
                }
            }
        }
        try t.expectEqualStrings("hello", decoded_msg.?);
        try t.expectEqual(@as(usize, 0), cursor.input().len);
    }

    // 2. Multiple frames in a single input chunk + early consumer stop preserves remainder
    {
        var cursor: FrameCursor(F) = .{};
        defer cursor.deinit(t.allocator);

        const h1 = (try config.encode(2)).bytes();
        const h2 = (try config.encode(3)).bytes();
        var wire: [32]u8 = undefined;
        var pos: usize = 0;
        @memcpy(wire[pos .. pos + h1.len], h1);
        pos += h1.len;
        @memcpy(wire[pos .. pos + 2], "ab");
        pos += 2;
        @memcpy(wire[pos .. pos + h2.len], h2);
        pos += h2.len;
        @memcpy(wire[pos .. pos + 3], "xyz");
        pos += 3;

        var chunk: []const u8 = wire[0..pos];
        // Decode first without committing -> second call sees same uncommitted frame
        const first_peek = (try cursor.step(config, .{}, null, chunk)).frame;
        try t.expectEqualStrings("ab", first_peek.message.payload);
        const first_again = (try cursor.step(config, .{}, null, chunk)).frame;
        try t.expectEqualStrings("ab", first_again.message.payload);
        cursor.commit(first_again.commit, &chunk);
        // Consumer stops early: second frame remains intact in chunk
        try t.expectEqual(h2.len + 3, chunk.len);

        const second = (try cursor.step(config, .{}, null, chunk)).frame;
        try t.expectEqualStrings("xyz", second.message.payload);
        cursor.commit(second.commit, &chunk);
        try t.expectEqual(@as(usize, 0), chunk.len);
    }

    // 3. Caller-provided buffer too small does not advance state; retry with larger buffer succeeds
    {
        var cursor: FrameCursor(F) = .{};
        defer cursor.deinit(t.allocator);
        const h = (try config.encode(5)).bytes();
        const dst = try cursor.appendSpace(t.allocator, h.len + 5);
        @memcpy(dst[0..h.len], h);
        @memcpy(dst[h.len .. h.len + 5], "world");
        cursor.buffer.items.len += h.len + 5;

        var small: [3]u8 = undefined;
        try t.expectError(error.MessageBufferTooSmall, cursor.step(config, .{}, &small, null));

        var big: [8]u8 = undefined;
        const ok = (try cursor.step(config, .{}, &big, null)).frame;
        try t.expectEqualStrings("world", ok.message.payload);
        cursor.commit(ok.commit, null);

        // Clean EOF after complete message
        cursor.eof = true;
        try t.expectEqual(FrameCursor(F).Step.eof, try cursor.step(config, .{}, null, null));
    }

    // 4. Fragment boundaries track message_id and end_of_message
    {
        var cursor: FrameCursor(F) = .{};
        defer cursor.deinit(t.allocator);
        const h = (try config.encode(5)).bytes();
        const dst = try cursor.appendSpace(t.allocator, h.len + 5);
        @memcpy(dst[0..h.len], h);
        @memcpy(dst[h.len .. h.len + 5], "12345");
        cursor.buffer.items.len += h.len + 5;

        var frag_buf: [2]u8 = undefined;
        const f1 = (try cursor.step(config, .{ .partial = true }, &frag_buf, null)).frame;
        try t.expectEqualStrings("12", f1.message.payload);
        try t.expect(!f1.message.context.end_of_message);
        const id = f1.message.context.message_id.?;
        cursor.commit(f1.commit, null);

        const f2 = (try cursor.step(config, .{ .partial = true }, &frag_buf, null)).frame;
        try t.expectEqualStrings("34", f2.message.payload);
        try t.expect(!f2.message.context.end_of_message);
        try t.expectEqual(id, f2.message.context.message_id.?);
        cursor.commit(f2.commit, null);

        const f3 = (try cursor.step(config, .{ .partial = true }, &frag_buf, null)).frame;
        try t.expectEqualStrings("5", f3.message.payload);
        try t.expect(f3.message.context.end_of_message);
        try t.expectEqual(id, f3.message.context.message_id.?);
        cursor.commit(f3.commit, null);
        try t.expect(!cursor.fragmenting);
        try t.expectEqual(id +% 1, cursor.message_id);
    }

    // 5. Truncated frame at EOF reports FramingError / UnexpectedEof
    {
        var cursor: FrameCursor(F) = .{};
        defer cursor.deinit(t.allocator);
        const h = (try config.encode(10)).bytes();
        const dst = try cursor.appendSpace(t.allocator, h.len + 2);
        @memcpy(dst[0..h.len], h);
        @memcpy(dst[h.len .. h.len + 2], "hi");
        cursor.buffer.items.len += h.len + 2;
        cursor.eof = true;
        try t.expectError(error.IncompleteMessage, cursor.step(config, .{}, null, null));
    }
}
