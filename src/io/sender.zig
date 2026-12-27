const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const c = @import("../execution/protocol.zig");
const request = @import("request.zig");
const fluent = @import("../execution/sender.zig");

/// Context protocol: associated Request with description/context/complete fields
/// (plus an optional `cancellable: bool` hint, set when the stop token can fire);
/// submit(*Request) and cancel(*Request), both thread-safe, infallible, nonblocking.
/// Backend signals exactly once, only after the OS releases all borrowed memory.
pub fn Sender(comptime ContextPointer: type, comptime kind: request.Kind) type {
    if (@typeInfo(ContextPointer) != .pointer or @typeInfo(ContextPointer).pointer.size != .one)
        @compileError("zigexec.io: context must be a single-item pointer to an I/O backend");
    const Context = @typeInfo(ContextPointer).pointer.child;
    return struct {
        context: ContextPointer,
        description: request.Description,
        pub const Values = request.Values(kind);
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            const backend_cancel = @hasDecl(Context, "IoCancellation") and c.StopCallbackFor(R) == c.StopCallback;
            return struct {
                context: ContextPointer,
                receiver: c.TypedReceiver(Values, R),
                output: Values = undefined,
                // Built once at connect (the final address); holds the only
                // copy of the description, so start touches no extra storage.
                node: Context.Request,
                stop_callback: if (backend_cancel) Context.IoCancellation else c.StopCallbackFor(R) = if (backend_cancel) undefined else .{},
                started: StartGuard = .{},
                const Op = @This();
                pub fn reset(self: *Op) void {
                    // Completion has released the backend's intrusive links and
                    // canceled requests. Keep the request description and wiring.
                    self.node = .{ .description = self.node.description, .context = self, .complete = complete };
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    const env = self.receiver.getEnv();
                    if (comptime backend_cancel) {
                        if (!self.stop_callback.bind(self.context, &self.node, env, self, cancel)) return self.receiver.setStopped();
                    } else {
                        if (comptime @hasField(Context.Request, "cancellable")) self.node.cancellable = env.stop_token.stopPossible();
                        if (!self.stop_callback.initIn(env, self, cancel)) return self.receiver.setStopped();
                    }
                    self.context.submit(&self.node);
                }
                fn cancel(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    self.context.cancel(&self.node);
                }
                fn complete(ctx: *anyopaque, result: request.Result) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (comptime backend_cancel) self.stop_callback.detach(self.context, &self.node) else self.stop_callback.deinit();
                    const receiver = self.receiver;
                    switch (result) {
                        .value => |value| {
                            self.output = request.decodeValue(kind, value);
                            receiver.setValue(&self.output);
                        },
                        .err => |err| receiver.setValue(err),
                        .stopped => receiver.setStopped(),
                    }
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{
                .context = self.context,
                .receiver = .init(receiver),
                .node = .{ .description = self.description, .context = out, .complete = @TypeOf(out.*).complete },
            };
        }
    };
}

pub fn make(comptime kind: request.Kind, context: anytype, description: request.Description) fluent.Sender(Sender(@TypeOf(context), kind)) {
    return fluent.asSender(Sender(@TypeOf(context), kind){ .context = context, .description = description });
}
