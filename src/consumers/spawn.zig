const lifetime = @import("../execution/cleanup.zig");
const connections = @import("../execution/connect.zig");
const environment = @import("../protocol/environment.zig");
const scope_contract = @import("../protocol/scope.zig");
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
    comptime scope_contract.requireScopeToken(@TypeOf(token), "spawn");
    const E = environment.Normalize(@TypeOf(env));
    const normalized = environment.normalize(env);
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
        operation: connections.Connection(S, *@This()) = undefined,
        retirement: lifetime.Cleanup(connections.Connection(S, *Self), Self, retire) = .{},
        pub fn getEnv(self: *@This()) E {
            if (inherited) return self.owner.state.env;
            return environment.normalize(self.env);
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
            self.retirement.start(&self.operation, self);
        }
        const Self = @This();
        fn retire(self: *Self) void {
            var association = self.association.take();
            self.getEnv().allocator.?.destroy(self);
            association.deinit(); // Only after ALL uses of the allocator end.
        }
    };
    // Reserve first, so the allocator can itself be a scope-protected resource.
    var association = token.tryAssociate();
    if (!association.isEngaged()) return error.ScopeClosed;
    errdefer association.deinit();
    const allocator = try normalized.getAllocator();
    const node = try allocator.create(Node);
    node.* = .{ .env = if (inherited) {} else env, .association = association.take(), .owner = if (managed) token else {} };
    connections.connectInto(&node.operation, &wrapped, node);
    node.operation.start(); // May reclaim node inline.
}
