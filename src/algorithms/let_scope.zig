//! Bind a lexical expression to stored inputs, or sequence an already-constructed
//! sender. A concrete sender does not consume the predecessor's completion values.
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const traits = @import("../detail/completion_traits.zig");
const c = @import("../execution/protocol.zig");

pub fn isExpression(comptime Body: type) bool {
    return @typeInfo(Body) == .@"struct" and @hasDecl(Body, "__zigexec_expression");
}

pub fn Scope(comptime S: type, comptime Body: type) type {
    const is_expr = isExpression(Body);
    const Next = if (is_expr) Body.Bound(S.Values) else Body;
    return struct {
        sender: S,
        body: Body,
        pub const Values = Next.Values;
        pub const can_error = traits.canError(S) or traits.canError(Next);
        pub const one_shot = traits.isOneShot(S) or traits.isOneShot(Next);
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            const track_body_discard = is_expr and c.senderNeedsDiscard(Body);
            const NextStorage = if (is_expr) c.ConnectedChild(Next, c.TypedReceiver(Values, R)) else c.OperationOf(Next, c.TypedReceiver(Values, R));
            return struct {
                body: if (is_expr) Body else void,
                receiver: c.TypedReceiver(Values, R),
                child: c.OperationOf(S, *Op) = undefined,
                next: NextStorage = if (is_expr) .{} else undefined,
                cleanup_pair: c.PairCleanup(NextStorage, c.OperationOf(S, *Op)) = .{},
                started: StartGuard = .{},
                body_owned: if (track_body_discard) bool else void = if (track_body_discard) true else {},
                const Op = @This();
                pub const needs_cleanup = @TypeOf(@as(Op, undefined).cleanup_pair).needs_cleanup or track_body_discard;
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (comptime track_body_discard) {
                        if (self.body_owned) {
                            self.body_owned = false;
                            c.discardSender(&self.body);
                        }
                    }
                    self.cleanup_pair.run(self, "cleanup_pair", "next", "child", continuation);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.child.start();
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, values: *const S.Values) void {
                    if (comptime is_expr) {
                        if (comptime track_body_discard) self.body_owned = false;
                        const next = self.body.bindInput(values);
                        self.next.connect(next, self.receiver);
                    } else {
                        // A concrete successor never receives the input tuple.
                        c.discardOwned(values);
                    }
                    self.next.start();
                    // Input storage remains in child while its owner retains the operation.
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
            out.* = .{ .body = if (comptime is_expr) self.body else {}, .receiver = .init(receiver) };
            c.connectChild(&out.child, self.sender, out);
            if (comptime !is_expr) {
                c.connectChild(&out.next, self.body, out.receiver);
            }
        }
    };
}
