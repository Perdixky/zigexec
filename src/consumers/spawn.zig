const c = @import("../execution/protocol.zig");
const Connection = @import("../execution/connect.zig").Connection;
const diagnostics = @import("../detail/diagnostics.zig");
const meta = @import("../meta.zig");
const Empty = @Tuple(&.{});

/// Eager, independently owned work. Explicit Env supplies allocation; scope
/// token supplies association/cancellation. Failure means sender never started.
/// ScopeClosed is a Zig extension to make rejected resource transfers visible.
pub fn spawn(sender: anytype, token: anytype, env: anytype) !void {
    return launch(sender, token, env, false);
}

/// A managed token's association pins its environment until after deallocation.
pub fn spawnInherited(sender: anytype, token: @import("../scopes/async_scope.zig").Token) !void {
    return launch(sender, token, token.state.env, true);
}

fn launch(sender: anytype, token: anytype, env: anytype, comptime inherited: bool) !void {
    comptime diagnostics.requireScopeToken(@TypeOf(token), "spawn");
    const E = @import("../execution/environment.zig").Normalize(@TypeOf(env));
    const normalized = @import("../execution/environment.zig").normalize(env);
    var wrapped = token.wrap(sender);
    const S = @TypeOf(wrapped);
    if (S.Values != Empty) @compileError("zigexec.spawn: task must complete with no values; consume results with then first");
    const managed = @TypeOf(token) == @import("../scopes/async_scope.zig").Token;
    const Association = @TypeOf(token.tryAssociate());
    const Node = struct {
        pub const defers_cleanup = true;
        env: if (inherited) void else @TypeOf(env),
        association: Association,
        owner: if (managed) @TypeOf(token) else void,
        operation: Connection(S, *@This()) = undefined,
        pub fn getEnv(self: *@This()) E {
            if (inherited) return self.owner.state.env;
            return @import("../execution/environment.zig").normalize(self.env);
        }
        pub fn setValue(self: *@This(), result: anytype) void {
            if (comptime meta.canError(@TypeOf(result))) {
                if (!managed) @compileError("zigexec.spawn: sender may complete with error; handle errors with an infallible uponError or letError before spawning");
                _ = result catch |err| self.owner.state.fail(err);
            }
            self.completeOwnership();
        }
        pub fn setStopped(self: *@This()) void {
            self.completeOwnership();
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
                node.getEnv().allocator.?.destroy(node);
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
    node.* = .{ .env = if (inherited) {} else env, .association = association.take(), .owner = if (managed) token else {} };
    c.connectInto(&node.operation, &wrapped, node);
    node.operation.start(); // May reclaim node inline.
}
