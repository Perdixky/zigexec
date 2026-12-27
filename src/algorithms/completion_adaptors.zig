//! Zig senders have a single success tuple. A variant groups the entire
//! tuple (including an empty tuple) into one tagged value.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
pub const Kind = enum { optional, err, variant };

pub fn Variant(comptime V: type) type {
    return union(enum) { value: V };
}

pub fn Adapt(comptime S: type, comptime kind: Kind) type {
    const fields = @typeInfo(S.Values).@"struct".field_types;
    if (kind == .optional and fields.len != 1)
        @compileError("zigexec.stoppedAsOptional: expected exactly one success value");
    return struct {
        sender: S,
        err: if (kind == .err) anyerror else void,
        pub const Values = switch (kind) {
            .optional => @Tuple(&.{?fields[0]}),
            .err => S.Values,
            .variant => @Tuple(&.{Variant(S.Values)}),
        };
        pub const forwards_value_scheduler = kind != .optional;
        pub const getCompletionBehaviour = behaviour.forward(S);
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                child: c.OperationOf(S, *Op) = undefined,
                storage: if (kind == .err) anyerror else Values,
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    switch (kind) {
                        .err => self.receiver.setValue(values),
                        .optional => self.receiver.setValueInto(&self.storage, .{c.moveValue(&values[0])}),
                        .variant => self.receiver.setValueInto(&self.storage, .{.{ .value = c.moveValue(values) }}),
                    }
                }
                pub fn setStopped(self: *Op) void {
                    switch (kind) {
                        .err => self.receiver.setValue(self.storage),
                        .optional => self.receiver.setValueInto(&self.storage, .{null}),
                        .variant => self.receiver.setStopped(),
                    }
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .storage = if (kind == .err) self.err else undefined };
            c.connectChild(&out.child, self.sender, out);
        }
    };
}
