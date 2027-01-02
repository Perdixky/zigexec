//! Simulated single-channel device. The caller pumps completion after start.
//! The same path is exercised by the host tests and a freestanding object build.
const std = @import("std");
const ex = @import("zigexec");
const connect = ex.execution.connect;

// As a freestanding root, trap on safety violations without a host console.
pub const panic = std.debug.no_panic;
pub const std_options_debug_io = std.Io.failing;
// std.Io.failing includes a memory-map stub whose signature needs an alignment.
pub const std_options: std.Options = .{ .page_size_min = 1, .page_size_max = 1 };

const Sample = struct { channel: u8, reading: u16 };

const Device = struct {
    pending: ?*anyopaque = null,
    notify: *const fn (*anyopaque, Sample) void = undefined,

    fn finish(self: *Device, sample: Sample) void {
        const op = self.pending.?;
        self.pending = null;
        self.notify(op, sample);
    }
};

const Read = struct {
    device: *Device,
    pub const Values = ex.Values(.{Sample});

    pub fn Operation(comptime R: type) type {
        return struct {
            device: *Device,
            receiver: ex.execution.receiver.Receiver(Values, R),

            pub fn start(self: *@This()) void {
                self.device.notify = ready;
                self.device.pending = self;
            }
            fn ready(ptr: *anyopaque, sample: Sample) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                self.receiver.setValue(.{sample});
            }
        };
    }

    pub fn connectInto(self: Read, out: anytype, receiver: anytype) void {
        out.* = .{ .device = self.device, .receiver = .init(receiver) };
    }
};

fn decode(sample: Sample) u32 {
    return (@as(u32, sample.channel) << 16) | sample.reading;
}

const Capture = struct {
    value: ?u32 = null,
    pub fn getEnv(_: *Capture) ex.protocol.environment.UnstoppableEnv {
        return .{};
    }
    pub fn setValue(self: *Capture, outcome: anyerror!ex.Values(.{u32})) void {
        self.value = (outcome catch unreachable)[0];
    }
    pub fn setStopped(_: *Capture) void {
        unreachable;
    }
};

export fn readSample(channel: u8, reading: u16) u32 {
    var device: Device = .{};
    var result: Capture = .{};
    var work = ex.then(Read{ .device = &device }, decode, .{});
    var op: connect.Connection(@TypeOf(work), *Capture) = undefined;
    connect.connectInto(&op, &work, &result);
    defer ex.execution.cleanup.cleanupOperation(&op);
    if (device.pending != null) return 0;
    op.start();
    if (result.value != null or device.pending == null) return 0;
    device.finish(.{ .channel = channel, .reading = reading });
    return result.value orelse 0;
}

test "a device sender delivers a typed result after start without a request protocol" {
    try std.testing.expectEqual(@as(u32, 0x03_1234), readSample(3, 0x1234));
}
