const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const res = @import("../io/resource.zig");

/// Hold the resource through the terminal completion and every item ack.
pub fn Guarded(comptime Source: type) type {
    return struct {
        sequence: Source,
        control: ?*res.Control,
        pub const Item = Source.Item;
        const Self = @This();

        pub fn Subscription(comptime R: type) type {
            return struct {
                child: ex.meta.OperationOf(ex.Sender(res.Guard(ex.Sender(Receive))), Finished) = undefined,
                const Op = @This();
                const Empty = ex.Values(.{});
                const Ack = if (@typeInfo(R) == .@"struct" and @hasDecl(R, "Next")) R.Next else @TypeOf(@as(R, undefined).setNext(@as(Item, undefined)));

                pub fn start(self: *Op) void {
                    self.child.start();
                }

                const Receive = struct {
                    sequence: Source,
                    items: R,
                    pub const Values = Empty;
                    pub fn Operation(comptime A: type) type {
                        return struct {
                            sub: Source.Subscription(Forward) = undefined,
                            pub fn start(self: *@This()) void {
                                self.sub.start();
                            }
                            const Forward = struct {
                                items: R,
                                terminal: ex.TypedReceiver(Empty, A),
                                pub const Next = Ack;
                                pub fn getEnv(self: @This()) ex.EnvOf(A) {
                                    return self.terminal.getEnv();
                                }
                                pub fn setNext(self: @This(), item: Item) Ack {
                                    return self.items.setNext(item);
                                }
                                pub fn setValue(self: @This(), values: *const Empty) void {
                                    self.terminal.setValue(values);
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.terminal.setError(err);
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.terminal.setStopped();
                                }
                            };
                        };
                    }
                    pub fn connectInto(self: Receive, out: anytype, receiver: anytype) void {
                        self.sequence.subscribeInto(&out.sub, Receive.Operation(@TypeOf(receiver)).Forward{
                            .items = self.items,
                            .terminal = .init(receiver),
                        });
                    }
                };

                const Finished = struct {
                    receiver: R,
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
                        return self.receiver.getEnv();
                    }
                    pub fn setValue(self: @This(), values: *const Empty) void {
                        self.receiver.setValue(values);
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.receiver.setError(err);
                    }
                    pub fn setStopped(self: @This()) void {
                        self.receiver.setStopped();
                    }
                };
            };
        }
        pub fn subscribeInto(self: Self, out: anytype, receiver: anytype) void {
            const Op = Subscription(@TypeOf(receiver));
            const receive = ex.asSender(Op.Receive{ .sequence = self.sequence, .items = receiver });
            core.connectChild(&out.child, res.guard(self.control, receive), Op.Finished{ .receiver = receiver });
        }
    };
}
