//! Message formats for the preconnection API.
const std = @import("std");

pub const Transport = enum { reliable_stream, datagram };
pub const DecodeOptions = struct { max_fragment: ?usize = null };
pub const Prefix = enum { u8_be, u16_be, u32_be, u64_be };

pub fn Progress(comptime Metadata: type) type {
    return union(enum) {
        need_input: usize,
        message: struct {
            consumed: usize,
            payload: []const u8,
            metadata: Metadata = if (Metadata == void) {} else undefined,
            end_of_message: bool = true,
        },
    };
}

pub const Encoded = struct {
    prefix: [8]u8 = undefined,
    prefix_len: u4 = 0,

    pub fn bytes(self: *const Encoded) []const u8 {
        return self.prefix[0..self.prefix_len];
    }
};

/// Custom stream encoders can emit a bounded inline prefix and a borrowed body.
/// The body can refer to the operation-owned outgoing message.
pub const EncodedMessage = struct { header: Encoded = .{}, payload: []const u8 };

pub const ByteStream = struct {
    chunk_bytes: u32 = 16 * 1024,
    pub const transport: Transport = .reliable_stream;
    pub const Metadata = void;
    pub const Decoder = struct {
        pub fn decode(_: *@This(), config: ByteStream, bytes: []const u8, _: DecodeOptions) !Progress(Metadata) {
            if (bytes.len == 0) return .{ .need_input = 1 };
            const count = @min(bytes.len, config.chunk_bytes);
            return .{ .message = .{ .consumed = count, .payload = bytes[0..count] } };
        }
        pub fn eof(_: *const @This(), buffered: usize) !void {
            std.safety.assert(buffered == 0);
        }
    };
    pub fn validate(self: ByteStream) !void {
        if (self.chunk_bytes == 0) return error.InvalidBufferLength;
    }
    pub fn readSize(self: ByteStream) usize {
        return self.chunk_bytes;
    }
    pub fn limit(self: ByteStream) usize {
        return self.chunk_bytes;
    }
    pub fn encode(_: ByteStream, _: usize) !Encoded {
        return .{};
    }
};

pub fn byteStream(options: ByteStream) ByteStream {
    return options;
}

pub const Datagram = struct {
    max_message_bytes: u32 = 65535,
    pub const transport: Transport = .datagram;
    pub const Metadata = void;
    pub fn validate(self: Datagram) !void {
        if (self.max_message_bytes == 0) return error.InvalidBufferLength;
    }
};

pub fn datagram(options: Datagram) Datagram {
    return options;
}

pub const LengthPrefixed = struct {
    prefix: Prefix = .u32_be,
    max_message_bytes: u32 = 64 * 1024,
    pub const transport: Transport = .reliable_stream;
    pub const Metadata = void;

    pub const Decoder = struct {
        remaining: ?usize = null,

        pub fn decode(self: *@This(), config: LengthPrefixed, input: []const u8, options: DecodeOptions) !Progress(Metadata) {
            var header: usize = 0;
            var length: usize = undefined;
            if (self.remaining) |remaining| {
                length = remaining;
            } else {
                header = prefixSize(config.prefix);
                if (input.len < header) return .{ .need_input = header - input.len };
                const declared: u64 = switch (config.prefix) {
                    .u8_be => input[0],
                    .u16_be => std.mem.readInt(u16, input[0..2], .big),
                    .u32_be => std.mem.readInt(u32, input[0..4], .big),
                    .u64_be => std.mem.readInt(u64, input[0..8], .big),
                };
                if (declared > config.max_message_bytes) return error.MessageTooBig;
                length = @intCast(declared);
            }
            const available = input.len - header;
            if (available < length and (options.max_fragment == null or available == 0)) return .{ .need_input = length - available };
            const count = @min(length, available, options.max_fragment orelse length);
            if (length != 0 and count == 0) return error.MessageBufferTooSmall;
            self.remaining = if (count == length) null else length - count;
            return .{ .message = .{
                .consumed = header + count,
                .payload = input[header..][0..count],
                .end_of_message = self.remaining == null,
            } };
        }

        pub fn eof(self: *const @This(), buffered: usize) !void {
            if (buffered != 0 or self.remaining != null) return error.IncompleteMessage;
        }
    };

    pub fn validate(self: LengthPrefixed) !void {
        if (self.max_message_bytes > maxLength(self.prefix) or @as(u64, self.max_message_bytes) + prefixSize(self.prefix) > std.math.maxInt(usize))
            return error.InvalidMessageLimit;
    }
    pub fn readSize(_: LengthPrefixed) usize {
        return 16 * 1024;
    }
    pub fn limit(self: LengthPrefixed) usize {
        return @as(usize, self.max_message_bytes) + prefixSize(self.prefix);
    }
    pub fn encode(self: LengthPrefixed, length: usize) !Encoded {
        if (length > self.max_message_bytes or length > maxLength(self.prefix)) return error.MessageTooBig;
        var output: Encoded = .{ .prefix_len = @intCast(prefixSize(self.prefix)) };
        switch (self.prefix) {
            .u8_be => output.prefix[0] = @intCast(length),
            .u16_be => std.mem.writeInt(u16, output.prefix[0..2], @intCast(length), .big),
            .u32_be => std.mem.writeInt(u32, output.prefix[0..4], @intCast(length), .big),
            .u64_be => std.mem.writeInt(u64, output.prefix[0..8], length, .big),
        }
        return output;
    }
};

fn prefixSize(prefix: Prefix) usize {
    return @as(usize, 1) << @as(u2, @backingInt(prefix));
}

fn maxLength(prefix: Prefix) u64 {
    return switch (prefix) {
        .u8_be => std.math.maxInt(u8),
        .u16_be => std.math.maxInt(u16),
        .u32_be => std.math.maxInt(u32),
        .u64_be => std.math.maxInt(u64),
    };
}

pub fn lengthPrefixed(options: LengthPrefixed) LengthPrefixed {
    return options;
}

test "length prefix decoder handles every split, empty frames, trailing data and EOF" {
    const config = lengthPrefixed(.{ .max_message_bytes = 8 });
    const bytes = "\x00\x00\x00\x03abc\x00\x00\x00\x00";
    for (0..7) |split| {
        var decoder: LengthPrefixed.Decoder = .{};
        try std.testing.expect((try decoder.decode(config, bytes[0..split], .{})) == .need_input);
        if (split > 0) try std.testing.expectError(error.IncompleteMessage, decoder.eof(split));
        const first = (try decoder.decode(config, bytes, .{})).message;
        try std.testing.expectEqualStrings("abc", first.payload);
        const second = (try decoder.decode(config, bytes[first.consumed..], .{})).message;
        try std.testing.expectEqualStrings("", second.payload);
        try decoder.eof(0);
    }
    var decoder: LengthPrefixed.Decoder = .{};
    try std.testing.expectError(error.MessageTooBig, decoder.decode(config, "\xff\xff\xff\xff", .{}));
    const first = (try decoder.decode(config, bytes[0..5], .{ .max_fragment = std.math.maxInt(usize) })).message;
    try std.testing.expectEqualStrings("a", first.payload);
    try std.testing.expect(!first.end_of_message);
    try std.testing.expectError(error.IncompleteMessage, decoder.eof(0));
    const last = (try decoder.decode(config, bytes[5..], .{ .max_fragment = std.math.maxInt(usize) })).message;
    try std.testing.expectEqualStrings("bc", last.payload);
    try std.testing.expect(last.end_of_message);
}
