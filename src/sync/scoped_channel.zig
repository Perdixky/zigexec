//! Move the channel and its allocated ring into the completion.
const std = @import("std");
const receiver_contract = @import("../protocol/receiver.zig");
const receivers = @import("../execution/receiver.zig");

pub const ChannelOptions = struct {
    capacity: usize,
    allocator: ?std.mem.Allocator = null,
    peak_occupancy: ?*std.atomic.Value(usize) = null,
};

pub fn Open(comptime Channel: type) type {
    return struct {
        options: ChannelOptions,
        pub const Values = @Tuple(&.{Channel});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                options: ChannelOptions,
                receiver: receivers.Receiver(Values, R),
                const Op = @This();

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    const env = self.getEnv();
                    if (env.stop_token.stopRequested()) return self.receiver.setStopped();
                    const allocator = self.options.allocator orelse (env.getAllocator() catch |err| return self.receiver.setValue(err));
                    var channel = Channel.init(allocator, self.options.capacity) catch |err| return self.receiver.setValue(err);
                    channel.peak_occupancy = self.options.peak_occupancy;
                    self.receiver.setValue(.{channel});
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .options = self.options, .receiver = .init(receiver) };
        }
    };
}
