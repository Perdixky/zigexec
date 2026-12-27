//! A tagged choice of senders, with space for only the selected operation.
const behaviour = @import("../detail/completion_behaviour.zig");
const c = @import("../execution/protocol.zig");
const scheduling = @import("../detail/scheduled.zig");
const diagnostics = @import("../detail/diagnostics.zig");
const alternatives = @import("../detail/alternatives.zig");

pub fn VariantSender(comptime Choice: type) type {
    if (@typeInfo(Choice) != .@"union" or @typeInfo(Choice).@"union".tag_type == null)
        @compileError("zigexec.variantSender: expected a tagged union of senders");
    const fields = @typeInfo(Choice).@"union";
    if (fields.field_types.len == 0)
        @compileError("zigexec.variantSender: requires at least one sender");
    for (fields.field_types, fields.field_names) |S, name| {
        if (!diagnostics.isSender(S))
            @compileError("zigexec.variantSender: field '" ++ name ++ "' must be a sender, got " ++ @typeName(S));
    }
    const Success = alternatives.Success(fields);
    const Scheduler = blk: {
        const first = fields.field_types[0];
        if (!scheduling.hasCompletionScheduler(first)) break :blk void;
        const T = scheduling.CompletionScheduler(first);
        for (fields.field_types[1..]) |S| {
            if (!scheduling.hasCompletionScheduler(S) or scheduling.CompletionScheduler(S) != T) break :blk void;
        }
        break :blk T;
    };
    return struct {
        choice: Choice,
        const Self = @This();
        pub const Values = Success.Values;
        pub fn getCompletionBehaviour(comptime E: type) behaviour.CompletionBehaviour {
            var result = behaviour.getCompletionBehaviour(fields.field_types[0], E);
            for (fields.field_types[1..]) |S| result = result.common(behaviour.getCompletionBehaviour(S, E));
            return result;
        }
        pub const __zigexec_known_scheduler = Scheduler != void;
        pub fn getCompletionScheduler(self: Self) Scheduler {
            if (Scheduler == void) @compileError("zigexec.getCompletionScheduler: variant branches need a common success scheduler type");
            return switch (self.choice) {
                inline else => |sender| scheduling.getCompletionScheduler(sender),
            };
        }
        pub const needs_discard = blk: {
            for (fields.field_types) |S| if (c.senderNeedsDiscard(S)) break :blk true;
            break :blk false;
        };

        pub fn transfersResources(self: Self) bool {
            return switch (self.choice) {
                inline else => |sender| c.transfersResources(sender),
            };
        }

        pub fn discard(self: *Self) void {
            switch (self.choice) {
                inline else => |*sender| c.discardSender(sender),
            }
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                // Homogeneous branches connect straight to the outer receiver.
                receiver: if (Success.uniform) void else c.TypedReceiver(Values, R),
                output: if (Success.uniform) void else Values = undefined,
                active: Storage,
                const Op = @This();
                pub const __zigexec_repeated = c.isRepeated(R);
                fn Receiver(comptime S: type) type {
                    return if (Success.uniform) R else c.TypedReceiver(S.Values, *Op);
                }
                const Storage = blk: {
                    var ops: [fields.field_types.len]type = undefined;
                    for (fields.field_types, 0..) |S, i|
                        ops[i] = c.OperationOf(S, Receiver(S));
                    break :blk @Union(.auto, fields.tag_type, fields.field_names, &ops, &@splat(.{}));
                };
                pub const needs_cleanup = alternatives.needsCleanup(Storage);

                const async_reset = blk: {
                    for (@typeInfo(Storage).@"union".field_types) |Child| {
                        if (c.resetKind(Child) == .async_cleanup) break :blk true;
                    }
                    break :blk false;
                };
                pub const reset = if (async_reset) resetAsync else resetSync;
                fn resetSync(self: *Op) void {
                    switch (self.active) {
                        inline else => |*child| c.resetOperationSync(child),
                    }
                }
                fn resetAsync(self: *Op, after: c.CleanupContinuation) void {
                    switch (self.active) {
                        inline else => |*child| c.resetOperation(child, after),
                    }
                }

                pub fn start(self: *Op) void {
                    switch (self.active) {
                        inline else => |*child| child.start(),
                    }
                }
                pub fn deinitAsync(self: *Op, after: anytype) void {
                    switch (self.active) {
                        inline else => |*child| c.cleanupOperation(child, after),
                    }
                }
                pub fn getEnv(self: *Op) c.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    self.receiver.setValueInto(&self.output, Success.pack(values));
                }
                pub fn setStopped(self: *Op) void {
                    self.receiver.setStopped();
                }
            };
        }

        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            const Op = Operation(@TypeOf(receiver));
            switch (self.choice) {
                inline else => |sender, tag| {
                    const name = @tagName(tag);
                    out.* = .{
                        .receiver = if (Success.uniform) {} else .init(receiver),
                        .active = @unionInit(Op.Storage, name, undefined),
                    };
                    const target = if (Success.uniform) receiver else Op.Receiver(@TypeOf(sender)).init(out);
                    c.connectChild(&@field(out.active, name), sender, target);
                },
            }
        }
    };
}
