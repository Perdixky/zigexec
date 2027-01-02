const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const child_slots = @import("../execution/child_slot.zig");
const lifetime = @import("../execution/cleanup.zig");
const ownership = @import("../execution/ownership.zig");
const receivers = @import("../execution/receiver.zig");
const sender_contract = @import("../protocol/sender.zig");
const callback_contract = @import("../protocol/callback.zig");
const callable = @import("../meta/callable.zig");
const invocation = @import("../callbacks/invoke.zig");

pub fn Let(comptime S: type, comptime F: type, comptime channel: behavior.Channel) type {
    const Args = switch (channel) {
        .value => S.Values,
        .err => @Tuple(&.{anyerror}),
        .stopped => @Tuple(&.{}),
    };
    const stage = switch (channel) {
        .value => "letValue",
        .err => "letError",
        .stopped => "letStopped",
    };
    const concrete = sender_contract.isSender(F);
    const discard_pending = concrete and sender_contract.senderNeedsDiscard(F);
    const Result = if (concrete) F else callback_contract.CheckedResult(F, Args, stage);
    const Next = callable.Payload(Result);
    sender_contract.requireSender(Next, F, stage);
    const V = Next.Values;
    if (channel != .value and V != S.Values)
        @compileError("recovery sender must have the same Values tuple as the original sender");
    return struct {
        sender: S,
        callback: F,
        pub const Values = V;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.Topology.combine, &.{ S, Next }));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const pass = if (out == channel) behavior.Never else behavior.ChannelOf(S, E, out);
            const selected = behavior.ChannelOf(S, E, channel);
            if (!selected.reachable) return pass;
            var next = behavior.Follow(selected, behavior.ChannelOf(Next, E, out));
            // The factory may fail, or a previously consumed sender may stop,
            // before a successor is connected. Only this arm retires S.
            if ((out == .err and @typeInfo(Result) == .error_union and @import("../meta.zig").canError(Result)) or
                (out == .stopped and discard_pending))
                next = behavior.Either(next, selected);
            if (next.reachable and lifetime.cleanupMaySuspend(S, E)) next = behavior.SuspendPath(next);
            return behavior.Either(pass, next);
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                callback: F,
                pending: if (discard_pending) bool else void = if (discard_pending) true else {},
                receiver: receivers.Receiver(V, R),
                cleanup_child: if (suspend_cleanup) lifetime.Cleanup(Child, Op, retired) else void = undefined,
                saved: if (suspend_cleanup) Args else void = undefined,
                storage: Storage = .{ .child = undefined },
                const Op = @This();
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const reset = if (operation_contract.hasReset(Storage)) resetChild else null;
                fn resetChild(self: *Op) lifetime.ResetResult(Storage) {
                    return lifetime.resetOperation(&self.storage);
                }

                const Child = operation_contract.ChildOf(S, *Op);
                const Downstream = receivers.Receiver(V, R);
                const Follow = child_slots.DynamicChild(Next, Downstream);

                // Fixed inputs under repeat stay connected for reset.
                const reuse = !receivers.isRepeated(R);
                const suspend_cleanup = reuse and lifetime.DeinitResult(Child) != void;
                // A factory may replace the predecessor in the union.
                const Storage = if (!reuse) struct {
                    child: Child,
                    next: Follow = .{},
                    const Fixed = @This();
                    const Parts = @Tuple(&.{ *Follow, *Child });
                    pub const deinit = if (operation_contract.hasDeinit(Follow) or operation_contract.hasDeinit(Child)) releaseChildren else null;
                    pub const reset = if (operation_contract.hasReset(Follow) or operation_contract.hasReset(Child)) resetChildren else null;
                    fn releaseChildren(self: *Fixed) lifetime.DeinitAllResult(Parts) {
                        return lifetime.cleanupOperations(.{ &self.next, &self.child });
                    }
                    fn resetChildren(self: *Fixed) lifetime.ResetAllResult(Parts) {
                        return lifetime.resetOperations(.{ &self.next, &self.child });
                    }
                } else if (!operation_contract.hasDeinit(Child) and !operation_contract.hasDeinit(Follow)) union {
                    child: Child,
                    next: Follow.Operation,
                } else union(enum) {
                    child: Child,
                    empty,
                    next: Follow.Operation,

                    const Children = &[_]type{ Child, Follow.Operation };
                    const Release = lifetime.Visit(*@This(), .deinit, Children, selected);
                    pub fn deinit(storage: *@This()) Release.Result {
                        return Release.run(storage);
                    }
                    fn selected(storage: *@This(), comptime i: usize) ?*Children[i] {
                        return switch (i) {
                            0 => if (storage.* == .child) &storage.child else null,
                            1 => if (storage.* == .next) &storage.next else null,
                            else => unreachable,
                        };
                    }
                };
                pub const deinit = if (discard_pending or operation_contract.hasDeinit(Storage)) releaseStorage else null;
                fn releaseStorage(self: *Op) lifetime.DeinitResult(Storage) {
                    if (discard_pending and self.pending) {
                        self.pending = false;
                        lifetime.discardSender(&self.callback);
                    }
                    return lifetime.cleanupOperation(&self.storage);
                }
                pub fn start(self: *Op) void {
                    self.storage.child.start();
                }
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn dispatch(self: *Op, args: Args) void {
                    if (suspend_cleanup) {
                        self.saved = args;
                        return self.cleanup_child.start(&self.storage.child, self);
                    }
                    if (comptime reuse and operation_contract.hasDeinit(Child)) {
                        lifetime.cleanupOperation(&self.storage.child);
                        self.storage = .empty;
                    }
                    self.apply(args);
                }

                fn retired(self: *Op) void {
                    // A fallible factory can complete us without a successor.
                    self.storage = .empty;
                    self.apply(self.saved);
                }

                fn apply(self: *Op, args: Args) void {
                    if (discard_pending) {
                        if (!self.pending) return self.receiver.setStopped();
                        self.pending = false;
                    }
                    const result = if (concrete) self.callback else invocation.invokeStored(&self.callback, args);
                    const sender = if (comptime @typeInfo(@TypeOf(result)) == .error_union)
                        result catch |err| return self.receiver.setValue(err)
                    else
                        result;
                    if (reuse) {
                        self.storage = .{ .next = undefined };
                        receivers.connectChild(&self.storage.next, sender, self.receiver);
                    } else self.storage.next.connect(sender, self.receiver);
                    self.storage.next.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    if (channel == .stopped) return self.receiver.setValue(result);
                    const values = result catch |err| {
                        if (channel == .err) self.dispatch(.{err}) else self.receiver.setValue(err);
                        return;
                    };
                    if (channel != .value) return self.receiver.setValue(values);
                    ownership.assertDetached(&values, &self.storage.child);
                    self.dispatch(values);
                }
                pub fn setStopped(self: *Op) void {
                    if (channel == .stopped) self.dispatch(.{}) else self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .callback = self.callback, .receiver = .init(receiver) };
            receivers.connectChild(&out.storage.child, self.sender, out);
        }
    };
}

pub fn letError(sender: anytype, callback: anytype) Let(@TypeOf(sender), @TypeOf(callback), .err) {
    return .{ .sender = sender, .callback = callback };
}

pub fn letStopped(sender: anytype, callback: anytype) Let(@TypeOf(sender), @TypeOf(callback), .stopped) {
    return .{ .sender = sender, .callback = callback };
}
