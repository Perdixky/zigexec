const ex = @import("zigexec");
const connections = ex.execution.connect;

const Receiver = struct {
    pub fn getEnv(_: *@This()) ex.protocol.environment.Env {
        return .{};
    }
    pub fn setValue(_: *@This(), _: anytype) void {}
};

test {
    var receiver: Receiver = .{};
    var sender = ex.justStopped(ex.Values(.{}));
    var connection: connections.Connection(@TypeOf(sender), *Receiver) = undefined;
    connections.connectInto(&connection, &sender, &receiver);
    connection.start();
}
