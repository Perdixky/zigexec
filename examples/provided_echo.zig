//! An echo subscribes once. Each next sender borrows the received slice until
//! sendAll finishes, including retries for short writes.
const std = @import("std");
const ex = @import("zigexec");
const Io = ex.io.For(*ex.IoUring);
pub const Pool = ex.IoUring.ProvidedBufferPool;
const Sequence = ex.IoUring.RecvSequence;

pub const Echo = struct {
    context: *ex.IoUring,
    socket: i32,
    pool: *Pool,

    pub const Loop = struct {
        echo: *Echo,
        pub const Values = ex.Values(.{});
        pub fn Operation(comptime R: type) type {
            return struct {
                target: Consumer(R),
                subscription: Sequence.Subscription(*Consumer(R)) = undefined,
                pub fn start(self: *@This()) void {
                    const stream = Sequence{ .fd = self.target.echo.socket, .pool = self.target.echo.pool };
                    stream.subscribeInto(&self.subscription, &self.target);
                    self.subscription.start();
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, r: anytype) void {
            out.* = .{ .target = .{ .echo = self.echo, .receiver = .init(r) } };
        }
    };
    pub fn call(self: *Echo) Loop {
        return .{ .echo = self };
    }
};
fn Consumer(comptime R: type) type {
    return struct {
        const Self = @This();
        echo: *Echo,
        receiver: ex.TypedReceiver(Echo.Loop.Values, R),
        write_error: ?anyerror = null,
        pub fn getEnv(self: *Self) ex.EnvOf(R) {
            return self.receiver.getEnv();
        }
        pub fn setNext(self: *Self, item: Sequence.Item) Sequence.Item.LetValue(Write).Then(Discard).LetError(EndOnError) {
            return item.letValue(Write, .{self.echo}).then(Discard, .{}).letError(EndOnError, .{self});
        }
        const EndOnError = struct {
            state: *Self,
            pub fn call(self: @This(), err: anyerror) ex.JustStopped(.{}) {
                self.state.write_error = err;
                return ex.justStopped(Echo.Loop.Values);
            }
        };
        pub fn setValue(self: *Self, values: *const Echo.Loop.Values) void {
            if (self.write_error) |err| return self.receiver.setError(err);
            self.receiver.setValue(values);
        }
        pub fn setError(self: *Self, err: anyerror) void {
            self.receiver.setError(self.write_error orelse err);
        }
        pub fn setStopped(self: *Self) void {
            if (self.write_error) |err| return self.receiver.setError(err);
            self.receiver.setStopped();
        }
    };
}
const Write = struct {
    echo: *Echo,
    pub fn call(self: @This(), bytes: []const u8) Io.SendAll {
        return Io.sendAll(self.echo.context, self.echo.socket, bytes, std.os.linux.MSG.NOSIGNAL);
    }
};
const Discard = struct {
    pub fn call(_: @This(), _: usize) void {}
};
