//! A sequence offers one item sender at a time. Its next sender acknowledges
//! the item after completing and cleaning up. A stopped acknowledgement ends
//! the subscription early.
const std = @import("std");
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const callable = @import("../detail/callable.zig");

fn ForEachImpl(comptime Sequence: type, comptime Handler: type) type {
    const Item = Sequence.Item;
    const Result = callable.InvokeResult(Handler, Item.Values);
    const Work = callable.Payload(Result);
    return struct {
        sequence: Sequence,
        handler: Handler,
        pub const Values = ex.Values(.{});
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                subscription: Sequence.Subscription(SequenceReceiver) = undefined,
                handler: Handler,
                receiver: ex.TypedReceiver(Values, R),
                failure: ?anyerror = null,
                stopped: bool = false,
                const Op = @This();

                pub fn start(self: *Op) void {
                    self.subscription.start();
                }

                const SequenceReceiver = struct {
                    op: *Op,
                    pub const Next = Ack;
                    pub fn getEnv(self: @This()) ex.EnvOf(R) {
                        return self.op.receiver.getEnv();
                    }
                    pub fn setNext(self: @This(), item: Item) Ack {
                        return .{ .op = self.op, .item = item };
                    }
                    pub fn setValue(self: @This(), _: *const Values) void {
                        if (self.op.failure) |err| return self.op.receiver.setError(err);
                        if (self.op.stopped or self.getEnv().stop_token.stopRequested()) return self.op.receiver.setStopped();
                        self.op.receiver.setValue(&.{});
                    }
                    pub fn setError(self: @This(), err: anyerror) void {
                        self.op.receiver.setError(self.op.failure orelse err);
                    }
                    pub fn setStopped(self: @This()) void {
                        if (self.op.failure) |err| return self.op.receiver.setError(err);
                        self.op.receiver.setStopped();
                    }
                };

                const Ack = struct {
                    op: *Op,
                    item: Item,
                    pub const Values = ex.Values(.{});
                    pub const can_error = false;
                    pub fn Operation(comptime A: type) type {
                        return struct {
                            parent: *Op,
                            receiver: ex.TypedReceiver(Ack.Values, A),
                            item_op: ex.meta.OperationOf(Item, ItemReceiver) = undefined,
                            work: ex.meta.OperationOf(Work, WorkReceiver) = undefined,
                            connected: bool = false,
                            const State = @This();

                            pub fn start(self: *State) void {
                                self.item_op.start();
                            }
                            pub fn cleanup(self: *State, continuation: anytype) void {
                                if (self.connected)
                                    ex.cleanupOperations(.{ &self.work, &self.item_op }, continuation)
                                else
                                    ex.cleanupOperation(&self.item_op, continuation);
                            }
                            fn fail(self: *State, err: anyerror) void {
                                self.parent.failure = err;
                                self.receiver.setStopped();
                            }
                            const ItemReceiver = struct {
                                state: *State,
                                pub fn getEnv(self: @This()) ex.EnvOf(A) {
                                    return self.state.receiver.getEnv();
                                }
                                pub fn setValue(self: @This(), values: *const Item.Values) void {
                                    const state = self.state;
                                    if (self.getEnv().stop_token.stopRequested()) return self.setStopped();
                                    const result = callable.invokeStored(&state.parent.handler, values.*);
                                    const sender = if (@typeInfo(Result) == .error_union)
                                        result catch |err| return state.fail(err)
                                    else
                                        result;
                                    core.connectChild(&state.work, sender, WorkReceiver{ .state = state });
                                    state.connected = true;
                                    state.work.start();
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.state.fail(err);
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.state.parent.stopped = true;
                                    self.state.receiver.setStopped();
                                }
                            };
                            const WorkReceiver = struct {
                                state: *State,
                                pub fn getEnv(self: @This()) ex.EnvOf(A) {
                                    return self.state.receiver.getEnv();
                                }
                                pub fn setValue(self: @This(), _: *const Work.Values) void {
                                    self.state.receiver.setValue(&.{});
                                }
                                pub fn setError(self: @This(), err: anyerror) void {
                                    self.state.fail(err);
                                }
                                pub fn setStopped(self: @This()) void {
                                    self.state.parent.stopped = true;
                                    self.state.receiver.setStopped();
                                }
                            };
                        };
                    }
                    pub fn connectInto(self: Ack, out: anytype, receiver: anytype) void {
                        out.* = .{ .parent = self.op, .receiver = .init(receiver) };
                        core.connectChild(&out.item_op, self.item, Ack.Operation(@TypeOf(receiver)).ItemReceiver{ .state = out });
                    }
                };
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .handler = self.handler, .receiver = .init(receiver) };
            self.sequence.subscribeInto(&out.subscription, Operation(@TypeOf(receiver)).SequenceReceiver{ .op = out });
        }
    };
}

pub fn ForEach(comptime Sequence: type, comptime Handler: type) type {
    return ex.Sender(ForEachImpl(Sequence, callable.Stored(Handler)));
}

pub fn forEach(sequence: anytype, handler: anytype) ForEach(@TypeOf(sequence), @TypeOf(handler)) {
    const F = ForEach(@TypeOf(sequence), @TypeOf(handler)).Implementation;
    return ex.asSender(F{ .sequence = sequence, .handler = handler });
}

pub const Pull = @import("pull.zig").Pull;
