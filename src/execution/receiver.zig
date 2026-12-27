const value_traits = @import("value_traits.zig");
const completion = @import("completion.zig");
const meta = @import("../meta.zig");
const Completion = completion.Completion;
const ValueRef = completion.ValueRef;
/// Statically dispatched receiver handle. Stores only R, never a vtable or Env.
/// Completion values borrow stable operation storage retained by its owner;
/// completion may destroy the operation.
pub fn TypedReceiver(comptime Values: type, comptime R: type) type {
    return struct {
        pub const __zigexec_repeated = isRepeated(R);
        target: R,
        const Self = @This();
        const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
        pub fn init(target: R) Self {
            if (!@hasDecl(T, "getEnv"))
                @compileError("zigexec.receiver: provide getEnv() returning an Env");
            if (!@hasDecl(T, "setValue"))
                @compileError("zigexec.receiver: provide setValue(self, result: Errors!ValueRef(Values)) void");
            const signature = @typeInfo(@TypeOf(T.setValue)).@"fn";
            if (signature.param_types.len != 2 or signature.return_type != void)
                @compileError("zigexec.receiver: expected setValue(self, result) void");
            if (signature.param_types[1]) |Result| {
                if (@typeInfo(Result) != .error_union)
                    @compileError("zigexec.receiver: setValue must accept an error union");
                const Payload = @typeInfo(Result).error_union.payload;
                if (comptime Payload == *const Values and value_traits.containsOwned(Values))
                    @compileError("zigexec.receiver: owned results require ValueRef(Values) or a by-value receiver");
                if (Payload != ValueRef(Values) and Payload != Values)
                    @compileError("zigexec.receiver: incompatible setValue success payload");
            }
            return .{ .target = target };
        }
        pub fn getEnv(self: Self) EnvOf(R) {
            return self.target.getEnv();
        }
        /// Preserve the error set at each call site, including error{} for
        /// a plain success. Only a by-value receiver takes the tuple by move.
        pub inline fn setValue(self: Self, result: anytype) void {
            const Errors = meta.ErrorSet(@TypeOf(result));
            const normalized: Errors!ValueRef(Values) = result;
            const Param = @typeInfo(@TypeOf(T.setValue)).@"fn".param_types[1];
            if (comptime Param != null and @typeInfo(Param.?).error_union.payload == Values) {
                const values = normalized catch |err| return self.target.setValue(err);
                return self.target.setValue(value_traits.moveValue(values));
            }
            self.target.setValue(normalized);
        }
        /// A delayed error must reach the receiver with the same error set
        /// it had at the call site. Capture the forwarding function only on
        /// this path, so infallible senders never instantiate error delivery.
        pub const Failure = struct {
            err: anyerror,
            forward: *const fn (Self, anyerror) void,

            pub fn init(err: anytype) Failure {
                const Errors = @TypeOf(err);
                if (comptime !meta.canError(Errors)) unreachable;
                return .{ .err = err, .forward = struct {
                    fn send(receiver: Self, stored: anyerror) void {
                        receiver.setValue(@as(Errors, @errorCast(stored)));
                    }
                }.send };
            }

            pub fn deliver(self: Failure, receiver: Self) void {
                self.forward(receiver, self.err);
            }
        };

        /// A handoff can either borrow stable child storage or take ownership
        /// of the tuple before retiring the child.
        pub fn Pending(comptime borrow: bool) type {
            return union(enum) {
                value: if (borrow) ValueRef(Values) else Values,
                err: Failure,
                stopped,

                pub fn discardValue(self: *@This()) void {
                    if (comptime value_traits.containsOwned(Values)) {
                        if (self.* == .value)
                            value_traits.discardOwned(if (borrow) self.value else &self.value);
                    }
                }

                pub fn deliver(self: *@This(), receiver: Self) void {
                    switch (self.*) {
                        .value => |*v| receiver.setValue(if (borrow) v.* else v),
                        .err => |failure| failure.deliver(receiver),
                        .stopped => receiver.setStopped(),
                    }
                }
            };
        }

        /// Publish runtime fields from stable operation storage. The call
        /// can destroy the operation, just like setValue.
        pub fn setValueInto(self: Self, storage: *Values, values: Values) void {
            _ = @import("../detail/workarounds.zig").tupleRefWorkaround(storage, values);
            self.setValue(storage);
        }
        /// Move from owned source storage into stable completion storage. Both
        /// slots must be distinct. Mark the source as no longer owning the
        /// value before calling this method. The receiver takes ownership and
        /// may destroy the operation inline.
        pub fn setValueMove(self: Self, storage: *Values, source: *Values) void {
            self.setValueInto(storage, value_traits.moveValue(source));
        }
        pub fn setStopped(self: Self) void {
            self.target.setStopped();
        }
        pub fn completeRef(self: Self, result: @import("completion.zig").CompletionRef(Values)) void {
            switch (result) {
                .value => |v| self.setValue(v),
                .err => |e| self.setValue(e),
                .stopped => self.setStopped(),
            }
        }
        pub fn complete(self: Self, result: ValueRef(Completion(Values))) void {
            switch (result.*) {
                .value => |*v| self.setValue(v),
                .err => |e| self.setValue(e),
                .stopped => self.setStopped(),
            }
        }
    };
}

/// Fixed child receivers forward this compile-time context. An operation
/// may share storage destructively only when it will not be restarted.
pub fn isRepeated(comptime R: type) bool {
    const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
    return @hasDecl(T, "__zigexec_repeated") and T.__zigexec_repeated;
}

/// Every sender specializes its operation on the concrete receiver type; the
/// node state (F, schedulers, scope) is statically visible inside it.
pub fn OperationOf(comptime S: type, comptime R: type) type {
    return S.Operation(R);
}

/// Consume the original slot. The facade delegates to its implementation
/// without moving it twice. The implementation receives the owned value.
pub fn connectFrom(out: anytype, source: anytype, receiver: anytype) void {
    const S = @TypeOf(source.*);
    const checked: *OperationOf(S, @TypeOf(receiver)) = out;
    if (comptime @hasDecl(S, "__zigexec_facade")) return source.connectInto(checked, receiver);
    value_traits.moveSlot(source).connectInto(checked, receiver);
}

/// An adaptor already owns its child by value. Forward plain temporaries
/// directly, materializing a mutable slot only for a custom move hook.
pub fn connectChild(out: anytype, sender: anytype, receiver: anytype) void {
    const S = @TypeOf(sender);
    const checked: *OperationOf(S, @TypeOf(receiver)) = out;
    if (comptime @hasDecl(S, "__zigexec_facade")) return connectChild(checked, sender.inner, receiver);
    if (comptime value_traits.hasMove(S)) {
        var owned = sender;
        return connectFrom(checked, &owned, receiver);
    }
    sender.connectInto(checked, receiver);
}

pub fn EnvOf(comptime R: type) type {
    const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
    return @typeInfo(@TypeOf(T.getEnv)).@"fn".return_type.?;
}
pub fn StopCallbackFor(comptime R: type) type {
    const Token = @FieldType(EnvOf(R), "stop_token");
    return if (Token == @import("environment.zig").NeverStopToken) NoStopCallback else @import("../cancellation/stop.zig").StopCallback;
}
const NoStopCallback = struct {
    pub fn initIn(_: *@This(), _: anytype, _: *anyopaque, _: *const fn (*anyopaque) void) bool {
        return true;
    }
    pub fn init(_: *@This(), _: @import("environment.zig").NeverStopToken, _: *anyopaque, _: *const fn (*anyopaque) void) void {}
    pub fn deinit(_: *@This()) void {}
};
