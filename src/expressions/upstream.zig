const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const Expression = @import("chain.zig").Expression;

pub const Upstream = Expression(Input);

/// Borrow the nearest letValue scope's completion storage without rebuilding a
/// just sender. Business callbacks keep their declared argument types.
pub fn upstream() Upstream {
    return .{ .inner = .{} };
}

const Input = struct {
    pub const needs_discard = false;
    pub const Applied = fluent.Sender;
    pub fn apply(_: @This(), sender: anytype) Applied(@TypeOf(sender)) {
        return fluent.asSender(sender);
    }
    pub fn Bound(comptime Values: type) type {
        return fluent.Sender(Borrowed(Values));
    }
    pub fn bindInput(_: @This(), input: anytype) Bound(@typeInfo(@TypeOf(input)).pointer.child) {
        return fluent.asSender(Borrowed(@typeInfo(@TypeOf(input)).pointer.child){ .input = input });
    }
};

// Internal view: its owner is the enclosing operation tree, never a stack tuple.
fn Borrowed(comptime V: type) type {
    return struct {
        input: *const V,
        pub const Values = V;
        pub const can_error = false;
        pub const one_shot = @import("../execution/value_traits.zig").containsOwned(V);
        pub fn Operation(comptime R: type) type {
            return struct {
                input: *const V,
                receiver: core.TypedReceiver(V, R),
                pending: if (one_shot) bool else void = if (one_shot) true else {},
                pub const needs_cleanup = one_shot;
                pub fn cleanup(self: *@This(), after: anytype) void {
                    if (one_shot and self.pending) {
                        self.pending = false;
                        core.discardOwned(self.input);
                    }
                    after.run();
                }
                pub fn start(self: *@This()) void {
                    if (one_shot) self.pending = false;
                    self.receiver.setValue(self.input);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .input = self.input, .receiver = .init(receiver) };
        }
    };
}
