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
            return struct {
                body: if (is_expr) Body else void,
                receiver: c.TypedReceiver(Values, R),
                child: c.OperationOf(S, *Op) = undefined,
                next: c.OperationOf(Next, c.TypedReceiver(Values, R)) = undefined,
                started: StartGuard = .{},
                next_connected: if (is_expr) bool else void = if (is_expr) false else {},
                const Op = @This();
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (comptime !is_expr) {
                        c.cleanupOperations(.{ &self.next, &self.child }, continuation);
                    } else if (self.next_connected) {
                        c.cleanupOperations(.{ &self.next, &self.child }, continuation);
                    } else {
                        c.cleanupOperation(&self.child, continuation);
                    }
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
                        const next = self.body.bindInput(values);
                        c.connectChild(&self.next, next, self.receiver);
                        self.next_connected = true;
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
