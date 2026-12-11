//! P3149 + P3815 `associate`: eagerly associates a sender with a scope token
//! and returns a directly composable value-owning one-shot Sender.
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const traits = @import("../detail/completion_traits.zig");
const diagnostics = @import("../detail/diagnostics.zig");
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
        pub const can_error = traits.canError(Wrapped);
        pub const one_shot = true;

        /// Release an unconnected association (for example in `defer`/`errdefer`).
        pub fn deinit(self: *Impl) void {
            self.association.deinit();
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
        /// C++ P3149 copy construction of an associated sender.
        pub fn clone(self: *const Impl) Impl {
            return .{ .wrapped = self.wrapped, .association = self.association.tryAssociate() };
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: c.TypedReceiver(Values, R),
                association: Association = .{},
                child: c.OperationOf(Wrapped, c.TypedReceiver(Values, R)) = undefined,
                started: StartGuard = .{},
                pub fn cleanup(self: *@This(), continuation: anytype) void {
                    if (self.association.isEngaged()) {
                        const ReleaseAfter = struct {
                            after: @TypeOf(continuation),
                            association: Association,
                            pub fn run(next: @This()) void {
                                var assoc = next.association;
                                assoc.deinit();
                                next.after.run();
                            }
                        };
                        c.cleanupOperation(&self.child, ReleaseAfter{
                            .after = continuation,
                            .association = self.association.take(),
                        });
                    } else {
                        continuation.run();
                    }
                }
                pub fn start(self: *@This()) void {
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
/// allocating or starting, returning a directly composable one-shot sender.
pub fn associate(sender: anytype, token: anytype) Associated(@TypeOf(sender), @TypeOf(token)) {
    comptime diagnostics.requireScopeToken(@TypeOf(token), "associate");
    return .{ .inner = .{ .wrapped = token.wrap(sender), .association = token.tryAssociate() } };
}
