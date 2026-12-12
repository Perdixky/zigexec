//! A single request with typed, operation-owned kernel input and output storage.
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const raw = @import("sender.zig");
const Kind = @import("request.zig").Kind;

pub fn Prepared(comptime Context: type, comptime kind: Kind, comptime Spec: type) type {
    const Leaf = fluent.Sender(raw.Sender(Context, kind));
    return struct {
        context: Context,
        spec: Spec,
        pub const Values = Spec.Values;
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                context: Context,
                spec: Spec,
                state: Spec.State = undefined,
                receiver: core.TypedReceiver(Values, R),
                child: core.OperationOf(Leaf, *Op) = undefined,
                output: Values = undefined,
                const Op = @This();

                pub fn getEnv(self: *Op) core.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
                    const desc = self.spec.prepare(&self.state) catch |err| return self.receiver.setError(err);
                    @import("../execution/protocol.zig").connectChild(&self.child, raw.make(kind, self.context, desc), self);
                    self.child.start();
                }
                pub fn setValue(self: *Op, values: *const Leaf.Values) void {
                    self.output = self.spec.decode(&self.state, values.*) catch |err| return self.receiver.setError(err);
                    self.receiver.setValue(&self.output);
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
            out.* = .{ .context = self.context, .spec = self.spec, .receiver = .init(receiver) };
        }
    };
}

pub fn make(comptime kind: Kind, context: anytype, spec: anytype) fluent.Sender(Prepared(@TypeOf(context), kind, @TypeOf(spec))) {
    return fluent.asSender(Prepared(@TypeOf(context), kind, @TypeOf(spec)){ .context = context, .spec = spec });
}
