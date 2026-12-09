//! exec::subscribe also accepts a plain sender as a sequence with one item.
const core = @import("../execution/protocol.zig");
const traits = @import("../detail/completion_traits.zig");
const Empty = @Tuple(&.{});

pub fn isSequence(comptime S: type) bool {
    return switch (@typeInfo(S)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(S, "subscribeInto"),
        else => false,
    };
}

pub fn ItemOf(comptime S: type) type {
    return if (isSequence(S)) S.Item else S;
}

pub fn NextSender(comptime R: type, comptime Item: type) type {
    const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
    const Next = if (@hasDecl(T, "Next")) T.Next else @TypeOf(@as(R, undefined).setNext(@as(Item, undefined)));
    if (Next.Values != Empty or traits.canError(Next))
        @compileError("setNext must return a sender with empty success and no error channel");
    return Next;
}

fn BreakReceiver(comptime R: type) type {
    return struct {
        receiver: R,
        pub fn getEnv(self: @This()) core.EnvOf(R) {
            return self.receiver.getEnv();
        }
        pub fn setValue(self: @This(), _: *const Empty) void {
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
    if (isSequence(S)) return S.Subscription(R);
    return core.OperationOf(Next, BreakReceiver(R));
}

pub fn subscribeInto(out: anytype, source: anytype, receiver: anytype) void {
    const S = @TypeOf(source);
    const R = @TypeOf(receiver);
    const slot: *Subscription(S, R) = out;
    if (comptime isSequence(S)) return source.subscribeInto(slot, receiver);
    core.connectChild(slot, receiver.setNext(source), BreakReceiver(R){ .receiver = receiver });
}
