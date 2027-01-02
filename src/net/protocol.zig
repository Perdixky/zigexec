//! Framer contracts. Datagram framing needs neither a stream decoder nor
//! an encoder. Resolve those methods only for the corresponding stream path.
const framing = @import("framing.zig");
const Context = @import("message.zig").Context;

pub fn isStream(comptime F: type) bool {
    if (!@hasDecl(F, "transport")) @compileError("zigexec.net: framer must declare transport");
    const transport: framing.Transport = F.transport;
    return transport == .reliable_stream;
}

pub fn Metadata(comptime F: type) type {
    if (!@hasDecl(F, "Metadata") or @TypeOf(F.Metadata) != type)
        @compileError("zigexec.net: framer must declare a Metadata type");
    return F.Metadata;
}

fn expectResult(comptime Result: type, comptime Payload: type, comptime method: []const u8) void {
    if (@typeInfo(Result) != .error_union or @typeInfo(Result).error_union.payload != Payload)
        @compileError("zigexec.net: " ++ method ++ " must return an error union with payload " ++ @typeName(Payload));
}

/// Decoders are copied before a step and committed only after successful
/// delivery. A stream framer also supplies readSize() and limit().
pub fn Decoder(comptime F: type) type {
    if (!isStream(F)) return void;
    if (!@hasDecl(F, "Decoder") or @TypeOf(F.Decoder) != type)
        @compileError("zigexec.net: a stream framer must declare a Decoder type");
    const D = F.Decoder;
    const config: F = undefined;
    const bytes: []const u8 = undefined;
    const options: framing.DecodeOptions = .{};
    const decoder: *D = undefined;
    expectResult(@TypeOf(decoder.decode(config, bytes, options)), framing.Progress(Metadata(F)), "decode");
    expectResult(@TypeOf(decoder.eof(@as(usize, undefined))), void, "eof");
    return D;
}

/// Custom encoders borrow the outgoing value from stable operation storage.
pub fn hasCustomEncoder(comptime F: type) bool {
    if (!isStream(F) or !@hasDecl(F, "encodeMessage") or @TypeOf(F.encodeMessage) == @TypeOf(null)) return false;
    if (@typeInfo(@TypeOf(F.encodeMessage)) != .@"fn" or !@hasDecl(F, "Outgoing") or @TypeOf(F.Outgoing) != type)
        @compileError("zigexec.net: encodeMessage requires an Outgoing type and a method");
    const config: F = undefined;
    expectResult(@TypeOf(config.encodeMessage(@as(*const F.Outgoing, undefined), @as(Context, undefined))), framing.EncodedMessage, "encodeMessage");
    return true;
}

pub fn Outgoing(comptime F: type) type {
    if (hasCustomEncoder(F)) return F.Outgoing;
    if (isStream(F)) expectResult(@TypeOf(@as(F, undefined).encode(@as(usize, undefined))), framing.Encoded, "encode");
    return []const u8;
}
