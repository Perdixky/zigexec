//! P3149 + P3815 `associate`: eagerly associates a sender with a scope token
//! and holds that association until operation cleanup.
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const diagnostics = @import("../detail/diagnostics.zig");
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");

pub fn Associated(comptime S: type, comptime Token: type) type {
    comptime diagnostics.requireScopeToken(Token, "associate");
    const Wrapped = @TypeOf(@as(Token, undefined).wrap(@as(S, undefined)));
    const Association = @TypeOf(@as(Token, undefined).tryAssociate());
    return fluent.Sender(struct {
        wrapped: Wrapped,
        association: Association,
        const Impl = @This();
        pub const Values = Wrapped.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            // A rejected association stops immediately.
            return behaviour.getCompletionBehaviour(Wrapped, E).common(.inline_completion);
        }
        pub const can_clone = !c.senderNeedsDiscard(Wrapped);

        /// Release an unconnected association (for example in `defer`/`errdefer`),
        /// together with any pre-connect resources owned by the wrapped sender.
        pub fn deinit(self: *Impl) void {
            if (!self.association.isEngaged()) return;
            var association = self.association.take();
            c.discardSender(&self.wrapped);
            // A synchronous join may destroy the storage containing this sender.
            association.deinit();
        }
        /// Set this associated sender to disengaged, making `deinit()` a no-op,
        /// and return ownership of the association.
        pub fn move(self: *Impl) Impl {
            return .{ .wrapped = self.wrapped, .association = self.association.take() };
        }
        pub fn isEngaged(self: Impl) bool {
            return self.association.isEngaged();
        }
        /// Acquire an independent association on the same scope, mirroring
        /// C++ P3149 copy construction of an associated sender. Rejected at
        /// compile time when the wrapped sender owns pre-connect resources.
        pub fn clone(self: *const Impl) Impl {
            if (comptime !can_clone)
                @compileError("zigexec.Associated.clone: cannot clone a sender with pre-connect resources");
            return .{ .wrapped = self.wrapped, .association = self.association.tryAssociate() };
        }

        pub fn Operation(comptime R: type) type {
            const ChildOp = c.OperationOf(Wrapped, c.TypedReceiver(Values, R));
            const child_needs_cleanup = c.needsCleanup(ChildOp);
            return struct {
                receiver: c.TypedReceiver(Values, R),
                association: Association = .{},
                child: ChildOp = undefined,
                cleanup_after: if (child_needs_cleanup) c.CleanupContinuation else void = if (child_needs_cleanup) .noop else {},
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = true;

                fn finishRelease(self: *Op) void {
                    const after = self.cleanup_after;
                    var assoc = self.association.take();
                    assoc.deinit();
                    after.run();
                }

                pub fn deinitAsync(self: *Op, continuation: anytype) void {
                    if (!self.association.isEngaged()) return continuation.run();
                    if (comptime child_needs_cleanup) {
                        self.cleanup_after = c.CleanupContinuation.fromValue(continuation);
                        c.cleanupOperation(&self.child, c.CleanupContinuation.init(self, finishRelease));
                    } else {
                        var assoc = self.association.take();
                        assoc.deinit();
                        continuation.run();
                    }
                }
                pub fn reset(self: *Op, after: c.CleanupContinuation) void {
                    if (!self.association.isEngaged()) return after.run();
                    c.resetOperation(&self.child, after);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    if (!self.association.isEngaged()) {
                        self.receiver.setStopped();
                        return;
                    }
                    self.child.start();
                }
            };
        }

        pub fn connectInto(self: Impl, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .association = self.association };
            if (out.association.isEngaged()) {
                c.connectChild(&out.child, self.wrapped, out.receiver);
            }
        }
    });
}

/// P3149 + P3815 `associate`: eagerly acquire a scope association without
/// allocating or starting the wrapped sender.
pub fn associate(sender: anytype, token: anytype) Associated(@TypeOf(sender), @TypeOf(token)) {
    comptime diagnostics.requireScopeToken(@TypeOf(token), "associate");
    var wrapped = token.wrap(sender);
    const association = token.tryAssociate();
    if (!association.isEngaged()) {
        c.discardSender(&wrapped);
    }
    return .{ .inner = .{ .wrapped = wrapped, .association = association } };
}
