//! A tagged choice of senders, with space for only the selected operation.
const behavior = @import("../protocol/completion_behavior.zig");
const operation_contract = @import("../protocol/operation.zig");
const receiver_contract = @import("../protocol/receiver.zig");
const scheduler_contract = @import("../protocol/scheduler.zig");
const lifetime = @import("../execution/cleanup.zig");
const receivers = @import("../execution/receiver.zig");
const sender_contract = @import("../protocol/sender.zig");
const scheduling = @import("../detail/scheduled.zig");
const alternatives = @import("../detail/alternatives.zig");

pub fn VariantSender(comptime Choice: type) type {
    if (@typeInfo(Choice) != .@"union" or @typeInfo(Choice).@"union".tag_type == null)
        @compileError("zigexec.variantSender: expected a tagged union of senders");
    const fields = @typeInfo(Choice).@"union";
    if (fields.field_types.len == 0)
        @compileError("zigexec.variantSender: requires at least one sender");
    for (fields.field_types, fields.field_names) |S, name| {
        if (!sender_contract.isSender(S))
            @compileError("zigexec.variantSender: field '" ++ name ++ "' must be a sender, got " ++ @typeName(S));
    }
    const Success = alternatives.Success(fields);
    const Scheduler = blk: {
        const first = fields.field_types[0];
        if (!scheduler_contract.hasCompletionScheduler(first)) break :blk void;
        const T = scheduler_contract.CompletionScheduler(first);
        for (fields.field_types[1..]) |S| {
            if (!scheduler_contract.hasCompletionScheduler(S) or scheduler_contract.CompletionScheduler(S) != T) break :blk void;
        }
        break :blk T;
    };
    return struct {
        choice: Choice,
        const Self = @This();
        pub const Values = Success.Values;
        pub const CompletionBehavior = behavior.Routes(Route, behavior.bind(behavior.Topology.combine, fields.field_types));
        fn Route(comptime E: type, comptime out: behavior.Channel) type {
            return behavior.Alternatives(fields.field_types, E, out);
        }
        pub const getCompletionScheduler = if (Scheduler != void) selectedScheduler else null;
        fn selectedScheduler(self: Self) Scheduler {
            return switch (self.choice) {
                inline else => |sender| scheduling.getCompletionScheduler(sender),
            };
        }
        pub const discard = blk: {
            for (fields.field_types) |S| if (sender_contract.senderNeedsDiscard(S)) break :blk release;
            break :blk null;
        };

        pub fn transfersResources(self: Self) bool {
            return switch (self.choice) {
                inline else => |sender| lifetime.transfersResources(sender),
            };
        }

        fn release(self: *Self) void {
            switch (self.choice) {
                inline else => |*sender| lifetime.discardSender(sender),
            }
        }

        pub fn Operation(comptime R: type) type {
            return struct {
                // Homogeneous branches connect straight to the outer receiver.
                receiver: if (Success.uniform) void else receivers.Receiver(Values, R),
                active: Storage,
                const Op = @This();
                pub const __zigexec_repeated = receivers.isRepeated(R);
                fn Receiver(comptime S: type) type {
                    return if (Success.uniform) R else receivers.Receiver(S.Values, *Op);
                }
                const Storage = blk: {
                    var ops: [fields.field_types.len]type = undefined;
                    for (fields.field_types, 0..) |S, i|
                        ops[i] = operation_contract.ChildOf(S, Receiver(S));
                    break :blk @Union(.auto, fields.tag_type, fields.field_names, &ops, &@splat(.{}));
                };

                const Children = @typeInfo(Storage).@"union".field_types;
                const Prepare = lifetime.Visit(*Op, .reset, Children, selected);
                const Release = lifetime.Visit(*Op, .deinit, Children, selected);
                fn selected(self: *Op, comptime i: usize) ?*Children[i] {
                    return if (self.active == @field(fields.tag_type.?, fields.field_names[i]))
                        &@field(self.active, fields.field_names[i])
                    else
                        null;
                }
                pub const reset = if (operation_contract.anyHook(Children, .reset)) Prepare.run else null;

                pub fn start(self: *Op) void {
                    switch (self.active) {
                        inline else => |*child| child.start(),
                    }
                }
                pub const deinit = if (operation_contract.anyHook(Children, .deinit)) Release.run else null;
                pub fn getEnv(self: *Op) receiver_contract.EnvOf(R) {
                    return self.receiver.getEnv();
                }
                pub fn setValue(self: *Op, result: anytype) void {
                    const values = result catch |err| return self.receiver.setValue(err);
                    self.receiver.setValue(Success.pack(values));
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
                    receivers.connectChild(&@field(out.active, name), sender, target);
                },
            }
        }
    };
}
