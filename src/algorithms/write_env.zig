//! P3284. Override only the supplied properties. The stop-token type stays
//! visible to children so unstoppable operations need no callback storage.
const behavior = @import("../protocol/completion_behavior.zig");
const environment = @import("../protocol/environment.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const scheduling = @import("../detail/scheduled.zig");

pub fn WriteEnv(comptime S: type, comptime Properties: type) type {
    return struct {
        sender: S,
        properties: Properties,
        pub const Values = S.Values;
        pub const getCompletionScheduler = scheduling.ForwardScheduler(@This()).get;
        fn Inner(comptime E: type) type {
            if (E == void) return void;
            const Token = @FieldType(if (@hasField(Properties, "stop_token")) environment.Normalize(Properties) else E, "stop_token");
            const Scheduler = environment.StartSchedulerOf(if (@hasField(Properties, "start_scheduler")) Properties else E);
            return environment.Environment(Token, Scheduler);
        }
        pub const __zigexec_sync_cleanup = !lifetime.cleanupMaySuspend(S, void);
        pub const CompletionBehavior = behavior.Routes(Route, topology);
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            return behavior.ChannelOf(S, Inner(E), out);
        }
        fn topology(comptime E: type) behavior.Topology {
            return behavior.topology(S, Inner(E));
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const E = Inner(receiver_contract.EnvOf(R));
            return struct {
                receiver: receivers.Receiver(Values, R),
                properties: Properties,
                child: ChildOp = undefined,
                const Op = @This();
                const ChildOp = operation_contract.ChildOf(S, *Op);
                pub const __zigexec_repeated = receivers.isRepeated(R);
                pub const deinit = lifetime.ForwardChild(Op).deinit;
                pub const reset = lifetime.ForwardChild(Op).reset;

                pub fn getEnv(self: *Op) E {
                    const outer = self.receiver.getEnv();
                    const overrides = environment.normalize(self.properties);
                    const updated = if (@hasField(Properties, "stop_token")) outer.withStopToken(overrides.stop_token) else outer;
                    var result = if (@hasField(Properties, "start_scheduler")) updated.withStartScheduler(overrides.start_scheduler) else updated;
                    inline for (@typeInfo(Properties).@"struct".field_names) |name| {
                        @field(result, name) = @field(overrides, name);
                    }
                    return result;
                }
                pub fn start(self: *Op) void {
                    self.child.start();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    self.receiver.setValue(result);
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver), .properties = self.properties };
            receivers.connectChild(&out.child, self.sender, out);
        }
    };
}

pub const Shield = struct { stop_token: tokens.NeverStopToken = .{} };
