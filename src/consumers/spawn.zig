const std = @import("std");
const c = @import("../execution/protocol.zig");
const Connection = @import("../execution/connect.zig").Connection;
const traits = @import("../detail/completion_traits.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const Empty = @Tuple(&.{});

/// Eager, independently owned work. Explicit Env supplies allocation; scope
/// token supplies association/cancellation. Failure means sender never started.
/// ScopeClosed is a Zig extension to make rejected resource transfers visible.
pub fn spawn(sender: anytype, token: anytype, env: anytype) !void {
    comptime diagnostics.requireScopeToken(@TypeOf(token), "spawn");
    const E = @import("../execution/environment.zig").Normalize(@TypeOf(env));
    const normalized = @import("../execution/environment.zig").normalize(env);
    const wrapped = token.wrap(sender);
    const S = @TypeOf(wrapped);
    if (S.Values != Empty) @compileError("zigexec.spawn: task must complete with no values; consume results with then first");
    if (comptime traits.canError(S)) @compileError("zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning");
    const Association = @TypeOf(token.tryAssociate());
    const Node = struct {
        pub const defers_cleanup = true;
        allocator: std.mem.Allocator,
        env: E,
        association: Association,
        operation: Connection(S, *@This()) = undefined,
        pub fn getEnv(self: *@This()) E {
            return self.env;
        }
        pub fn setValue(self: *@This(), _: *const Empty) void {
            self.completeOwnership();
        }
        pub fn setStopped(self: *@This()) void {
            self.completeOwnership();
        }
        pub fn setError(_: *@This(), err: anyerror) void {
            std.debug.panic("zigexec.spawn: sender violated can_error=false: {s}", .{@errorName(err)});
        }
        fn completeOwnership(self: *@This()) void {
            c.cleanupOperation(&self.operation, Retire{ .node = self });
        }
        const Self = @This();
        const Retire = struct {
            node: *Self,
            pub fn run(self: @This()) void {
                const node = self.node;
                var association = node.association.take();
                node.allocator.destroy(node);
                association.deinit(); // Only after ALL uses of the allocator end.
            }
        };
    };
    // Reserve first, so the allocator can itself be a scope-protected resource.
    var association = token.tryAssociate();
    if (!association.isEngaged()) return error.ScopeClosed;
    errdefer association.deinit();
    const allocator = try normalized.getAllocator();
    const node = try allocator.create(Node);
    node.* = .{ .allocator = allocator, .env = normalized, .association = association.take() };
    c.connectInto(&node.operation, wrapped, node);
    node.operation.start(); // May reclaim node inline.
}
