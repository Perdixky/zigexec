//! Hold an I/O resource borrow through a sequence's terminal completion and every item ack.
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const seq = @import("../seq/protocol.zig");
const seq_methods = @import("../seq/methods.zig");
const res = @import("resource.zig");
const Empty = @Tuple(&.{});

pub fn Guarded(comptime Source: type) type {
    return struct {
        sequence: Source,
        control: ?*res.Control,
        pub const Item = Source.Item;
        const Self = @This();

        const SequenceMethods = seq_methods.Methods(@This());
        pub const TransformEach = SequenceMethods.TransformEach;
        pub const transformEach = SequenceMethods.transformEach;
        pub const IgnoreAllValues = SequenceMethods.IgnoreAllValues;
        pub const ignoreAllValues = SequenceMethods.ignoreAllValues;

        pub fn Subscription(comptime R: type) type {
            return struct {
                child: core.OperationOf(fluent.Sender(res.Guard(fluent.Sender(Receive))), R) = undefined,
                started: StartGuard = .{},
                const Op = @This();
                const Ack = seq.NextSender(R, Item);

                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }

                pub fn cleanup(self: *Op, continuation: anytype) void {
                    core.cleanupOperation(&self.child, continuation);
                }

                const Receive = struct {
                    sequence: Source,
                    pub const Values = Empty;
                    pub fn Operation(comptime InnerR: type) type {
                        return struct {
                            receiver: core.TypedReceiver(Empty, InnerR),
                            child: seq.Subscription(Source, Forward) = undefined,
                            const InnerOp = @This();

                            pub fn start(self: *InnerOp) void {
                                self.child.start();
                            }
                            pub fn cleanup(self: *InnerOp, continuation: anytype) void {
                                core.cleanupOperation(&self.child, continuation);
                            }

                            const Forward = struct {
                                op: *InnerOp,
                                pub const Next = Ack;
                                pub fn getEnv(self: @This()) core.EnvOf(InnerR) {
                                    return self.op.receiver.getEnv();
                                }
                                pub fn setNext(self: @This(), item: Item) Next {
                                    return self.op.receiver.target.receiver.target.setNext(item);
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
                    pub fn connectInto(self: Receive, out: anytype, receiver: anytype) void {
                        out.* = .{ .receiver = .init(receiver) };
                        seq.subscribeInto(&out.child, self.sequence, Operation(@TypeOf(receiver)).Forward{ .op = out });
                    }
                };
            };
        }

        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            const Op = Subscription(@TypeOf(receiver));
            const receive = fluent.asSender(Op.Receive{ .sequence = self.sequence });
            out.* = .{};
            core.connectChild(&out.child, res.guard(self.control, receive), receiver);
        }
    };
}
