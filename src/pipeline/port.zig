//! Mirror-symmetric pipeline endpoint abstraction (`Port`).
//! A pull port (source) produces optional items (`?T`, `null` = EOF);
//! a push port (sink) consumes items (`T`, empty success values) and finishes.
const cb = @import("../callbacks/init.zig");
const callable = @import("../detail/callable.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const traits = @import("../detail/completion_traits.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const core = @import("../execution/protocol.zig");
const fluent = @import("../execution/sender.zig");
const types = @import("../types.zig");
const immediate = @import("../senders/immediate.zig");

const Empty = @Tuple(&.{});

pub const Direction = enum { pull, push };

pub fn directionOf(comptime T: type) ?Direction {
    if (@typeInfo(T) != .@"struct") return null;
    if (@hasDecl(T, "port_direction")) return T.port_direction;
    if (@hasDecl(T, "feed") or @hasDecl(T, "pull")) return .pull;
    if (@hasDecl(T, "push") and @hasDecl(T, "finish")) return .push;
    return null;
}

pub fn isPull(comptime T: type) bool {
    return directionOf(T) == .pull;
}

pub fn isPush(comptime T: type) bool {
    return directionOf(T) == .push;
}

/// Construct a pull port (source) from a synchronous (`?T` / `!?T`) or
/// asynchronous (`Sender(?T)` / `!Sender(?T)`) callback and captured args.
pub fn pull(comptime callback: anytype, args: anytype) Pull(cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .callback = cb.init(callback, args) };
}

/// Construct a push port (sink) from a synchronous (`void` / `!void`) or
/// asynchronous (`Sender({})` / `!Sender({})`) callback and captured args.
pub fn push(comptime callback: anytype, args: anytype) Push(cb.Resolved(callback, @TypeOf(args)), .{}) {
    return .{ .callback = cb.init(callback, args) };
}

pub fn Pull(comptime F: anytype, comptime arg_types: anytype) type {
    return Callback(.pull, F, arg_types);
}

pub fn Push(comptime F: anytype, comptime arg_types: anytype) type {
    return Callback(.push, F, arg_types);
}

/// Unified callback-backed endpoint parameterized by `Direction`.
/// Stateful callback structs taking `self: *@This()` persist state across
/// rounds because `self.callback` lives inside the pipeline operation.
pub fn Callback(comptime dir: Direction, comptime F: anytype, comptime arg_types: anytype) type {
    const C = cb.Type(F, arg_types);
    return switch (dir) {
        .pull => struct {
            callback: C,
            pub const port_direction: Direction = .pull;
            const Self = @This();

            pub fn pull(self: *Self) Invoke(.pull, C, Empty) {
                return fluent.asSender(InvokeImpl(.pull, C, Empty){ .callback = &self.callback, .args = .{} });
            }
        },
        .push => struct {
            callback: C,
            pub const port_direction: Direction = .push;
            const Self = @This();

            pub fn push(self: *Self, item: anytype) Invoke(.push, C, @Tuple(&.{@TypeOf(item)})) {
                return fluent.asSender(InvokeImpl(.push, C, @Tuple(&.{@TypeOf(item)})){
                    .callback = &self.callback,
                    .args = .{item},
                });
            }
            pub fn finish(_: *const Self) types.Just(.{}) {
                return fluent.asSender(immediate.just(.{}));
            }
        },
    };
}

fn Invoke(comptime dir: Direction, comptime C: type, comptime Args: type) type {
    return fluent.Sender(InvokeImpl(dir, C, Args));
}

fn InvokeImpl(comptime dir: Direction, comptime C: type, comptime Args: type) type {
    const stage = if (dir == .pull) "source.pull" else "sink.push";
    const Result = callable.CheckedResult(C, Args, stage);
    const P = callable.Payload(Result);
    const is_async = diagnostics.isSender(P);
    const is_fallible = @typeInfo(Result) == .error_union;

    switch (dir) {
        .pull => {
            if (is_async) {
                const fields = @typeInfo(P.Values).@"struct".field_types;
                if (fields.len != 1 or @typeInfo(fields[0]) != .optional)
                    @compileError("zigexec.source.pull: async pull sender must complete with one optional item (?T); got " ++ @typeName(P.Values));
            } else if (@typeInfo(P) != .optional) {
                @compileError("zigexec.source.pull: callback must return ?T, !?T, a sender of ?T, or !sender; got " ++ @typeName(P));
            }
        },
        .push => {
            if (is_async) {
                if (P.Values != Empty)
                    @compileError("zigexec.sink.push: async push sender must complete with empty values; got " ++ @typeName(P.Values));
            } else if (P != void) {
                @compileError("zigexec.sink.push: callback must return void, !void, a sender of {}, or !sender; got " ++ @typeName(P));
            }
        },
    }

    const ResultValues = if (is_async) P.Values else if (dir == .pull) @Tuple(&.{P}) else Empty;

    return struct {
        callback: *C,
        args: Args,
        pub const Values = ResultValues;
        pub const can_error = traits.fallible(Result) or (is_async and traits.canError(P));
        const Self = @This();

        pub fn Operation(comptime R: type) type {
            return struct {
                callback: *C,
                args: Args,
                receiver: core.TypedReceiver(Values, R),
                storage: if (is_async) core.ConnectedChild(P, core.TypedReceiver(Values, R)) else Values = if (is_async) .{} else undefined,
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = if (is_async) core.ConnectedChild(P, core.TypedReceiver(Values, R)).needs_cleanup else false;

                pub fn start(self: *Op) void {
                    self.started.begin();
                    const invoked = callable.invokeStored(self.callback, self.args);
                    const value = if (comptime is_fallible)
                        invoked catch |err| return self.receiver.setError(err)
                    else
                        invoked;
                    if (comptime is_async) {
                        self.storage.connect(value, self.receiver);
                        self.storage.start();
                    } else {
                        self.storage = if (comptime dir == .pull) .{value} else .{};
                        self.receiver.setValue(&self.storage);
                    }
                }

                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (comptime is_async) {
                        return self.storage.cleanup(continuation);
                    }
                    continuation.run();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .callback = self.callback, .args = self.args, .receiver = .init(receiver) };
        }
    };
}
