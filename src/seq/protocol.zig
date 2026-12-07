//! exec::subscribe also accepts a plain sender as a sequence with one item.
const ex = @import("../root.zig");
const core = @import("../execution/protocol.zig");
const traits = @import("../detail/completion_traits.zig");

pub fn ItemOf(comptime S: type) type {
    return if (@hasDecl(S, "subscribeInto")) S.Item else S;
}

pub fn NextSender(comptime R: type, comptime Item: type) type {
    const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
    const Next = if (@hasDecl(T, "Next")) T.Next else @TypeOf(@as(R, undefined).setNext(@as(Item, undefined)));
    if (Next.Values != ex.Values(.{}) or traits.canError(Next))
        @compileError("setNext must return a sender with empty success and no error channel");
    return Next;
}

fn BreakReceiver(comptime R: type) type {
    return struct {
        receiver: R,
        pub fn getEnv(self: @This()) ex.EnvOf(R) {
            return self.receiver.getEnv();
        }
        pub fn setValue(self: @This(), _: *const ex.Values(.{})) void {
            self.receiver.setValue(&.{});
        }
        pub fn setStopped(self: @This()) void {
            if (self.getEnv().stop_token.stopRequested()) return self.receiver.setStopped();
            self.receiver.setValue(&.{});
        }
        pub fn setError(_: @This(), _: anyerror) void {
            unreachable;
        }
    };
}

pub fn Subscription(comptime S: type, comptime R: type) type {
    const Next = NextSender(R, ItemOf(S));
    if (@hasDecl(S, "subscribeInto")) return S.Subscription(R);
    return ex.meta.OperationOf(Next, BreakReceiver(R));
}

pub fn subscribeInto(out: anytype, source: anytype, receiver: anytype) void {
    const S = @TypeOf(source);
    const R = @TypeOf(receiver);
    const slot: *Subscription(S, R) = out;
    if (@hasDecl(S, "subscribeInto")) return source.subscribeInto(slot, receiver);
    core.connectChild(slot, receiver.setNext(source), BreakReceiver(R){ .receiver = receiver });
}
