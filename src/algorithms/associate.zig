//! P3149 + P3815 `associate`: eagerly associates a sender with a scope token
//! and holds that association until operation cleanup.
const scope_contract = @import("../protocol/scope.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const sender_contract = @import("../protocol/sender.zig");
const fluent = @import("../execution/sender.zig");

pub fn Associated(comptime S: type, comptime Token: type) type {
    comptime scope_contract.requireScopeToken(Token, "associate");
    const Wrapped = @TypeOf(@as(Token, undefined).wrap(@as(S, undefined)));
    const Association = @TypeOf(@as(Token, undefined).tryAssociate());
    return fluent.Sender(struct {
        wrapped: Wrapped,
        association: Association,
        const Impl = @This();
        pub const Values = Wrapped.Values;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.topology, Wrapped));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            const path = behavior.ChannelOf(Wrapped, E, out);
            if (out == .stopped and (true)) return behavior.Either(path, behavior.Direct);
            return path;
        }

        /// Release an unconnected association (for example in `defer`/`errdefer`),
        /// together with any pre-connect resources owned by the wrapped sender.
        pub fn deinit(self: *Impl) void {
            if (!self.association.isEngaged()) return;
            var association = self.association.take();
            lifetime.discardSender(&self.wrapped);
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
        pub const clone = if (sender_contract.senderNeedsDiscard(Wrapped)) null else cloneAssociation;
        fn cloneAssociation(self: *const Impl) Impl {
            return .{ .wrapped = self.wrapped, .association = self.association.tryAssociate() };
        }

        pub fn Operation(comptime R: type) type {
            const ChildOp = operation_contract.ChildOf(Wrapped, receivers.Receiver(Values, R));
            return struct {
                receiver: receivers.Receiver(Values, R),
                association: Association = .{},
                child: ChildOp = undefined,
                const Op = @This();

                const Release = lifetime.Visit(*Op, .deinit, &.{ChildOp}, engaged);
                const Reset = lifetime.Visit(*Op, .reset, &.{ChildOp}, engaged);
                fn engaged(self: *Op, comptime _: usize) ?*ChildOp {
                    return if (self.association.isEngaged()) &self.child else null;
                }
                fn finishRelease(self: *Op) void {
                    if (!self.association.isEngaged()) return;
                    var assoc = self.association.take();
                    assoc.deinit();
                }
                pub fn deinit(self: *Op) if (Release.Result == void) void else Release.Result.Then(finishRelease, .{*Op}) {
                    if (Release.Result != void) return Release.run(self).then(finishRelease, .{self});
                    Release.run(self);
                    self.finishRelease();
                }
                pub const reset = if (operation_contract.hasReset(ChildOp)) Reset.run else null;
                pub fn start(self: *Op) void {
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
                receivers.connectChild(&out.child, self.wrapped, out.receiver);
            }
        }
    });
}

/// P3149 + P3815 `associate`: eagerly acquire a scope association without
/// allocating or starting the wrapped sender.
pub fn associate(sender: anytype, token: anytype) Associated(@TypeOf(sender), @TypeOf(token)) {
    comptime scope_contract.requireScopeToken(@TypeOf(token), "associate");
    var wrapped = token.wrap(sender);
    const association = token.tryAssociate();
    if (!association.isEngaged()) {
        lifetime.discardSender(&wrapped);
    }
    return .{ .inner = .{ .wrapped = wrapped, .association = association } };
}
