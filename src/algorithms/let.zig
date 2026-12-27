const behaviour = @import("../detail/completion_behaviour.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
const traits = @import("../execution/value_traits.zig");

pub const Channel = enum { value, err, stopped };

pub fn Let(comptime S: type, comptime F: type, comptime channel: Channel) type {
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
    const concrete = @import("../detail/diagnostics.zig").isSender(F);
    const discard_pending = concrete and c.senderNeedsDiscard(F);
    const Result = if (concrete) F else c.CheckedResult(F, Args, stage);
    const Next = c.Payload(Result);
    @import("../detail/diagnostics.zig").requireSender(Next, F, stage);
    const V = Next.Values;
    const scoped = traits.borrowsOperation(S.Values);
    if (channel != .value and V != S.Values)
        @compileError("recovery sender must have the same Values tuple as the original sender");
    return struct {
        sender: S,
        callback: F,
        pub const Values = V;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            const result = behaviour.chain(&.{ S, Next }, E);
            if (scoped or (!result.isSynchronous() and result.affinity == .unknown)) return result;
            // An otherwise inline chain may suspend while retiring its input.
            if (E == void) {
                if (maySuspend(c.Env) or maySuspend(c.UnstoppableEnv)) return result.afterCleanup();
            } else if (maySuspend(E)) return result.afterCleanup();
            return result;
        }
        fn maySuspend(comptime E: type) bool {
            const Probe = struct {
                pub fn getEnv(_: *@This()) E {
                    unreachable;
                }
            };
            return c.deinitKind(c.OperationOf(S, *Probe)) == .async_cleanup;
        }
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                // The factory may have replaced the predecessor in the union.
                pub const deinit_children = .{"storage"};
                callback: F,
                pending: if (discard_pending) bool else void = if (discard_pending) true else {},
                receiver: c.TypedReceiver(V, R),
                saved: if (suspend_cleanup) Args else void = undefined,
                storage: Storage = .{ .child = undefined },
                started: StartGuard = .{},
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                const Child = c.OperationOf(S, *Op);
                const Downstream = c.TypedReceiver(V, R);
                const Follow = c.DynamicChild(Next, Downstream);

                // A scoped view pins its owner. A fixed input under repeat
                // stays connected for reset. All other results can move out,
                // including slices into caller storage and unique handles.
                const reuse = !c.isRepeated(R) and !scoped;
                const suspend_cleanup = reuse and c.deinitKind(Child) == .async_cleanup;
                const cleanup = c.DeinitKind.combine(c.deinitKind(Child), c.deinitKind(Follow));
                const Storage = if (!reuse) struct {
                    pub const deinit_children = .{ "next", "child" };
                    deinit_state: c.DeinitStorage(.{ Follow, Child }) = .{},
                    child: Child,
                    next: Follow = .{},
                } else if (cleanup == .none) union {
                    child: Child,
                    next: Follow.Operation,
                } else union(enum) {
                    child: Child,
                    empty,
                    next: Follow.Operation,

                    pub const deinit_kind = cleanup;
                    pub fn deinitAsync(storage: *@This(), after: anytype) void {
                        switch (storage.*) {
                            .empty => after.run(),
                            inline else => |*op| c.cleanupOperation(op, after),
                        }
                    }
                };
                pub const needs_cleanup = discard_pending;
                pub fn deinit(self: *Op) void {
                    if (discard_pending and self.pending) {
                        self.pending = false;
                        c.discardSender(&self.callback);
                    }
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.storage.child.start();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                fn dispatch(self: *Op, args: Args) void {
                    if (suspend_cleanup) {
                        self.saved = args;
                        return c.cleanupOperation(&self.storage.child, c.CleanupContinuation.init(self, retired));
                    }
                    if (comptime reuse and c.needsCleanup(Child)) {
                        c.cleanupOperation(&self.storage.child, c.CleanupContinuation.noop);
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
                    const result = if (concrete) self.callback else c.invokeStored(&self.callback, args);
                    const sender = if (comptime @typeInfo(@TypeOf(result)) == .error_union)
                        result catch |err| return self.receiver.setValue(err)
                    else
                        result;
                    if (reuse) {
                        self.storage = .{ .next = undefined };
                        c.connectChild(&self.storage.next, sender, self.receiver);
                    } else self.storage.next.connect(sender, self.receiver);
                    self.storage.next.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| {
                        if (channel == .err) self.dispatch(.{err}) else self.receiver.setValue(err);
                        return;
                    };
                    if (channel != .value) return self.receiver.setValue(values);
                    if (reuse) traits.assertDetached(values, &self.storage.child);
                    self.dispatch(c.moveValue(values));
                }
                pub fn setStopped(self: *Op) void {
                    if (channel == .stopped) self.dispatch(.{}) else self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .callback = self.callback, .receiver = .init(receiver) };
            c.connectChild(&out.storage.child, self.sender, out);
        }
    };
}

pub fn letError(sender: anytype, callback: anytype) Let(@TypeOf(sender), @TypeOf(callback), .err) {
    return .{ .sender = sender, .callback = callback };
}

pub fn letStopped(sender: anytype, callback: anytype) Let(@TypeOf(sender), @TypeOf(callback), .stopped) {
    return .{ .sender = sender, .callback = callback };
}
