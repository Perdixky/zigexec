//! Operation-owned scope for letAsyncScope (P3296). The token has a distinct
//! type so only this scope may capture errors from fire-and-forget work.
const CountingScope = @import("counting_scope.zig");
const Mutex = @import("../detail/blocking.zig").Mutex;
const core = @import("../execution/protocol.zig");
const spawn_impl = @import("../consumers/spawn.zig");
const future = @import("../consumers/spawn_future.zig");

pub const State = struct {
    scope: CountingScope = .{},
    env: core.UnstoppableEnv = .{},
    mutex: Mutex = .{},
    failure: ?anyerror = null,

    pub fn fail(self: *State, err: anyerror) void {
        self.mutex.lock();
        if (self.failure == null) self.failure = err;
        self.mutex.unlock();
        self.scope.requestStop();
    }
};

pub const Token = struct {
    state: *State,
    pub const borrowed_result = true;
    pub fn tryAssociate(self: Token) CountingScope.Association {
        return self.state.scope.getToken().tryAssociate();
    }
    pub fn wrap(self: Token, sender: anytype) CountingScope.Token.Wrap(@TypeOf(sender)) {
        return self.state.scope.getToken().wrap(sender);
    }
    pub fn spawn(self: Token, sender: anytype) !void {
        return spawn_impl.spawnInherited(sender, self);
    }
    pub fn spawnFuture(self: Token, sender: anytype) !future.SpawnFuture(@TypeOf(sender), Token) {
        return future.spawnFuture(sender, self, self.state.env);
    }
    pub fn requestStop(self: Token) void {
        self.state.scope.requestStop();
    }
};
