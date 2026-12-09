const std = @import("std");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const traits = @import("../detail/completion_traits.zig");
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const seq = @import("protocol.zig");
const Empty = @Tuple(&.{});

// Store the first non-value item completion in one atomic word. Error codes
// are nonzero, and both sentinels are outside the set of valid error codes.
const Saved = struct {
    const Code = @Int(.unsigned, @bitSizeOf(anyerror));
    const Word = if (@bitSizeOf(Code) < 32) u32 else u64;
    const stopped = std.math.maxInt(Word);
    code: std.atomic.Value(Word) = .init(0),

    fn remember(self: *Saved, code: Word) void {
        _ = self.code.cmpxchgStrong(0, code, .release, .monotonic);
    }
    fn complete(self: *Saved, receiver: anytype) void {
        switch (self.code.load(.acquire)) {
            0 => receiver.setValue(&.{}),
            stopped => receiver.setStopped(),
            else => |code| receiver.setError(@errorFromInt(@as(Code, @intCast(code)))),
        }
    }
};

fn Acknowledgement(comptime Item: type) type {
    return struct {
        item: Item,
        saved: *Saved,
        pub const Values = Empty;
        pub const can_error = false;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                saved: *Saved,
                receiver: R,
                child: core.OperationOf(Item, *Op) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    core.cleanupOperation(&self.child, continuation);
                }
                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, _: *const Item.Values) void {
                    self.receiver.setValue(&.{});
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.saved.remember(@intFromError(err));
                    self.receiver.setStopped();
                }
                pub fn setStopped(self: *Op) void {
                    self.saved.remember(Saved.stopped);
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .saved = self.saved, .receiver = receiver };
            core.connectChild(&out.child, self.item, out);
        }
    };
}

fn Ignore(comptime S: type) type {
    const Item = seq.ItemOf(S);
    return struct {
        source: S,
        pub const Values = Empty;
        pub const can_error = traits.canError(Item) or (seq.isSequence(S) and traits.canError(S));
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                saved: Saved = .{},
                receiver: R,
                child: seq.Subscription(S, *Op) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const Next = Acknowledgement(Item);
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    core.cleanupOperation(&self.child, continuation);
                }
                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setNext(self: *Op, item: Item) Next {
                    return .{ .item = item, .saved = &self.saved };
                }
                pub fn setValue(self: *Op, _: *const Empty) void {
                    self.saved.complete(self.receiver);
                }
                pub fn setError(self: *Op, err: anyerror) void {
                    self.receiver.setError(err);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = receiver };
            seq.subscribeInto(&out.child, self.source, out);
        }
    };
}

pub fn IgnoreAllValues(comptime S: type) type {
    return fluent.Sender(Ignore(S));
}

pub fn ignoreAllValues(source: anytype) IgnoreAllValues(@TypeOf(source)) {
    return fluent.asSender(Ignore(@TypeOf(source)){ .source = source });
}
