//! P3284. Override only the supplied properties. The stop-token type stays
//! visible to children so unstoppable operations need no callback storage.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
const env = @import("../execution/environment.zig");

pub fn WriteEnv(comptime S: type, comptime Properties: type) type {
    return struct {
        sender: S,
        properties: Properties,
        pub const Values = S.Values;
        pub const forwards_value_scheduler = true;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            const Inner = if (@hasField(Properties, "stop_token")) env.Normalize(Properties) else E;
            return behaviour.getCompletionBehaviour(S, Inner);
        }
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            const E = if (@hasField(Properties, "stop_token")) env.Normalize(Properties) else c.EnvOf(R);
            return struct {
                pub const deinit_children = .{"child"};
                receiver: c.TypedReceiver(Values, R),
                properties: Properties,
                child: c.OperationOf(S, *Op) = undefined,
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                pub fn getEnv(self: *Op) E {
                    const outer = self.receiver.getEnv();
                    const overrides = env.normalize(self.properties);
                    var result = if (@hasField(Properties, "stop_token")) outer.withStopToken(overrides.stop_token) else outer;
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
            c.connectChild(&out.child, self.sender, out);
        }
    };
}

pub const Shield = struct { stop_token: c.NeverStopToken = .{} };
