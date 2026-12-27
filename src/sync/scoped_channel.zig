//! Operation-owned channel sender. Allocates on start, publishes a borrowed
//! ChannelView on the value channel, and drains + frees during cleanup.
const std = @import("std");
const core = @import("../execution/protocol.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;

pub const ChannelOptions = struct {
    capacity: usize,
    allocator: ?std.mem.Allocator = null,
    peak_occupancy: ?*std.atomic.Value(usize) = null,
};

pub fn View(comptime Channel: type) type {
    return struct {
        pub const borrowed_result = true;
        channel: *Channel,
        const Self = @This();

        pub const AsyncPush = Channel.AsyncPush;
        pub const AsyncPop = Channel.AsyncPop;
        pub const Send = Channel.Send;
        pub const SendOwned = Channel.SendOwned;
        pub const Receive = Channel.Receive;
        pub const Producer = Channel.Producer;
        pub const Consumer = Channel.Consumer;

        pub fn producer(self: Self) Producer {
            return self.channel.producer();
        }
        pub fn consumer(self: Self) Consumer {
            return self.channel.consumer();
        }
        pub fn tryPush(self: Self, item: Channel.PushInput) Channel.TryPushError!void {
            return self.channel.tryPush(item);
        }
        pub fn tryPop(self: Self) Channel.TryPopError!Channel.Value {
            return self.channel.tryPop();
        }
        pub fn asyncPush(self: Self, item: Channel.PushInput) AsyncPush {
            return self.channel.asyncPush(item);
        }
        pub fn asyncPop(self: Self) AsyncPop {
            return self.channel.asyncPop();
        }
        pub fn isClosed(self: Self) bool {
            return self.channel.isClosed();
        }
        pub fn capacity(self: Self) usize {
            return self.channel.capacity();
        }
        pub fn getAllocator(self: Self) std.mem.Allocator {
            return self.channel.getAllocator();
        }
        pub fn send(self: Self, value: anytype) Send {
            return self.channel.send(value);
        }
        pub fn sendOwned(self: Self, item: anytype) SendOwned {
            return self.channel.sendOwned(item);
        }
        pub fn receive(self: Self) Receive {
            return self.channel.receive();
        }
        pub fn close(self: Self) void {
            self.channel.close();
        }
        pub fn drain(self: Self) void {
            self.channel.drain();
        }
        pub fn setPeakOccupancy(self: Self, peak: ?*std.atomic.Value(usize)) void {
            self.channel.peak_occupancy = peak;
        }
    };
}

pub fn Open(comptime Channel: type) type {
    const ChannelView = View(Channel);
    return struct {
        options: ChannelOptions,
        pub const Values = @Tuple(&.{ChannelView});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                options: ChannelOptions,
                receiver: core.TypedReceiver(Values, R),
                channel: Channel = undefined,
                initialized: bool = false,
                output: Values = undefined,
                started: StartGuard = .{},
                const Op = @This();

                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    const env = self.getEnv();
                    if (env.stop_token.stopRequested()) return self.receiver.setStopped();
                    const allocator = self.options.allocator orelse (env.getAllocator() catch |err| return self.receiver.setValue(err));
                    self.channel = Channel.init(allocator, self.options.capacity) catch |err| return self.receiver.setValue(err);
                    self.channel.peak_occupancy = self.options.peak_occupancy;
                    self.initialized = true;
                    self.output = .{.{ .channel = &self.channel }};
                    self.receiver.setValue(&self.output);
                }
                // Each start creates a fresh channel, including its buffer.
                pub const reset = deinit;
                pub fn deinit(self: *Op) void {
                    if (self.initialized) {
                        self.initialized = false;
                        self.channel.deinit();
                    }
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .options = self.options, .receiver = .init(receiver) };
        }
    };
}
