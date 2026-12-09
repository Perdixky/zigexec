const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const traits = @import("../detail/completion_traits.zig");
const core = @import("../execution/protocol.zig");
const seq = @import("protocol.zig");
const callable = @import("../detail/callable.zig");
const isSender = @import("../detail/diagnostics.zig").isSender;
const Empty = @Tuple(&.{});

/// Apply a sender adaptor to each item sender at setNext. The source owns pacing.
pub fn TransformEach(comptime S: type, comptime Adaptor: type) type {
    const SourceItem = seq.ItemOf(S);
    const F = callable.Stored(Adaptor);
    return struct {
        source: S,
        adaptor: F,
        pub const Item = callable.InvokeResult(F, @Tuple(&.{SourceItem}));
        pub const can_error = seq.isSequence(S) and traits.canError(S);
        comptime {
            if (!isSender(Item)) @compileError("transformEach adaptor must return an item sender");
        }
        const Self = @This();

        const SequenceMethods = @import("methods.zig").Methods(@This());
        pub const TransformEach = SequenceMethods.TransformEach;
        pub const transformEach = SequenceMethods.transformEach;
        pub const IgnoreAllValues = SequenceMethods.IgnoreAllValues;
        pub const ignoreAllValues = SequenceMethods.ignoreAllValues;

        pub fn Subscription(comptime R: type) type {
            return struct {
                adaptor: F,
                receiver: R,
                child: seq.Subscription(S, Forward) = undefined,
                started: StartGuard = .{},
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    core.cleanupOperation(&self.child, continuation);
                }
                const Forward = struct {
                    op: *Op,
                    pub const Next = seq.NextSender(R, Item);
                    pub fn getEnv(self: @This()) core.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setNext(self: @This(), item: SourceItem) Next {
                        return self.op.receiver.setNext(callable.invokeStored(&self.op.adaptor, .{item}));
                    }
                    pub fn setValue(self: @This(), value: *const Empty) void {
                        self.op.receiver.setValue(value);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.op.receiver.setError(err);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.op.receiver.setStopped();
                    }
                };
            };
        }

        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .adaptor = self.adaptor, .receiver = receiver };
            seq.subscribeInto(&out.child, self.source, Subscription(@TypeOf(receiver)).Forward{ .op = out });
        }
    };
}

pub fn transformEach(source: anytype, adaptor: anytype) TransformEach(@TypeOf(source), @TypeOf(adaptor)) {
    return .{ .source = source, .adaptor = adaptor };
}
