//! Zig senders have a single success tuple. A variant groups the entire
//! tuple (including an empty tuple) into one tagged value.
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const scheduling = @import("../detail/scheduled.zig");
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
        pub const getCompletionScheduler = if (kind != .optional) scheduling.ForwardScheduler(@This()).get else null;
        pub const __zigexec_sync_cleanup = !lifetime.cleanupMaySuspend(S, void);
        pub const CompletionBehavior = if (kind == .variant) behavior.CompletionBehaviorOf(S) else behavior.Routes(Route, behavior.bind(behavior.topology, S));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            if (out == .stopped) return behavior.Never;
            const pass = behavior.ChannelOf(S, E, out);
            return if ((out == .err) == (kind == .err)) behavior.Either(pass, behavior.ChannelOf(S, E, .stopped)) else pass;
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: receivers.Receiver(Values, R),
                child: ChildOp = undefined,
                err: if (kind == .err) anyerror else void,
                const Op = @This();
                const ChildOp = operation_contract.ChildOf(S, *Op);
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;

                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    if (kind == .err) return self.receiver.setValue(result);
                    const values = result catch |err| return self.receiver.setValue(err);
                    self.receiver.setValue(if (kind == .optional) Values{values[0]} else Values{.{ .value = values }});
                }
                pub fn setStopped(self: *Op) void {
                    switch (kind) {
                        .err => self.receiver.setValue(self.err),
                        .optional => self.receiver.setValue(Values{null}),
                        .variant => self.receiver.setStopped(),
                    }
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .err = self.err };
            receivers.connectChild(&out.child, self.sender, out);
        }
    };
}
