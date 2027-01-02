//! Linux single-shot senders. The ring owns a submitted request until it
//! completes exactly once, after any in-flight cancellation has retired.
const tokens = @import("../protocol/stop_token.zig");
const receivers = @import("../execution/receiver.zig");
const request = @import("request.zig");
const fluent = @import("../execution/sender.zig");

const IoUring = @import("../backends/io_uring/context.zig");
const Registration = @import("../backends/io_uring/cancellation.zig").Registration;

pub fn Sender(comptime ContextPointer: type, comptime kind: request.Kind) type {
    const ring = ContextPointer == *IoUring;
    return struct {
        context: ContextPointer,
        description: request.Description,
        pub const Values = request.Values(kind);
        const Self = @This();
        pub const getCompletionScheduler = if (ring) completionScheduler else null;

        fn completionScheduler(self: Self) IoUring.Scheduler {
            return self.context.getScheduler();
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                const Request = @typeInfo(ContextPointer).pointer.child.Request;
                const watch = ring and receivers.StopCallbackFor(R) == tokens.StopCallback;

                context: ContextPointer,
                receiver: receivers.Receiver(Values, R),
                // Built once at connect (the final address); holds the only
                // copy of the description, so start touches no extra storage.
                node: Request,
                stop_callback: if (watch) Registration else receivers.StopCallbackFor(R) = if (watch) undefined else .{},
                const Op = @This();
                pub fn reset(self: *Op) void {
                    // Completion has released the ring's intrusive links and
                    // canceled requests. Keep the request description and wiring.
                    self.node = .{ .description = self.node.description, .context = self, .complete = complete };
                }

                pub fn start(self: *Op) void {
                    const env = self.receiver.getEnv();
                    if (comptime watch) {
                        if (!self.stop_callback.bind(self.context, &self.node, env, self, cancel)) return self.receiver.setStopped();
                    } else {
                        if (comptime @hasField(Request, "cancellable")) self.node.cancellable = env.stop_token.stopPossible();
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
                    if (comptime watch) self.stop_callback.detach(self.context, &self.node) else self.stop_callback.deinit();
                    const receiver = self.receiver;
                    switch (result) {
                        .value => |value| receiver.setValue(request.decodeValue(kind, value)),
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
