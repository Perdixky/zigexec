//! First completion wins; cancel peers and retire every branch before forwarding.
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const std = @import("std");
const ex = @import("../root.zig");
const hasBorrowedResult = @import("../execution/borrowed_io_result.zig").contains;
const retainUnlessDone = @import("../detail/lifetime.zig").retainUnlessDone;

fn validate(comptime Senders: type) void {
    if (@typeInfo(Senders) != .@"struct") @compileError("zigexec.whenAny: expected a tuple or named struct of senders");
    const fields = @typeInfo(Senders).@"struct";
    if (fields.field_types.len == 0) @compileError("zigexec.whenAny: requires at least one sender");
    for (fields.field_types) |S| @import("../detail/diagnostics.zig").requireSender(S, S, "whenAny");
}
// Zig receivers have a single Values tuple. Use a union only when the
// alternative success signatures differ, coalescing identical signatures.
fn signatureIndex(comptime Senders: type, comptime i: usize) usize {
    const senders = @typeInfo(Senders).@"struct".field_types;
    for (senders[0..i], 0..) |S, j| if (S.Values == senders[i].Values) return j;
    return i;
}

fn SuccessValues(comptime Senders: type) type {
    const fields = @typeInfo(Senders).@"struct";
    const n = fields.field_types.len;
    var types: [n]type = undefined;
    var names: [n][:0]const u8 = undefined;
    var count: usize = 0;
    for (fields.field_types, 0..) |S, i| {
        if (signatureIndex(Senders, i) != i) continue;
        types[count] = S.Values;
        names[count] = fields.field_names[i];
        count += 1;
    }
    if (count == 1) return types[0];
    const TagInt = std.math.IntFittingRange(0, count - 1);
    var tags: [count]TagInt = undefined;
    for (0..count) |i| tags[i] = @intCast(i);
    const Tag = @Enum(TagInt, .exhaustive, names[0..count], &tags);
    return @Tuple(&.{@Union(.auto, Tag, names[0..count], types[0..count], &@splat(.{}))});
}
fn Operations(comptime Senders: type, comptime Parent: type) type {
    const fields = @typeInfo(Senders).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |S, i| types[i] = ex.meta.OperationOf(S, Parent.Child(i));
    return @Tuple(&types);
}

pub fn WhenAny(comptime Senders: type) type {
    validate(Senders);
    const fields = @typeInfo(Senders).@"struct";
    const count = fields.field_types.len;
    const has_resources = blk: {
        for (fields.field_types) |S| if (hasBorrowedResult(S.Values)) break :blk true;
        break :blk false;
    };
    return struct {
        senders: Senders,
        pub const Values = SuccessValues(Senders);
        pub const can_error = blk: {
            for (fields.field_types) |S| if (@import("../detail/completion_traits.zig").canError(S)) {
                break :blk true;
            };
            break :blk false;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: ex.TypedReceiver(Values, R),
                children: Operations(Senders, Op) = undefined,
                stop: ex.StopSource = .{},
                parent_stop: ex.StopCallbackFor(R) = .{},
                remaining: std.atomic.Value(usize) = .init(count + 1),
                winner: std.atomic.Value(usize) = .init(count),
                result: ex.Completion(Values) = undefined,
                started: StartGuard = .{},
                cleaned: if (has_resources) [count]bool else void = if (has_resources) @splat(false) else {},
                const Op = @This();
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (has_resources)
                        self.cleanupAt(0, false, continuation)
                    else
                        @import("../execution/cleanup.zig").cleanupOperationTuple(&self.children, continuation);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.parent_stop.init(self.receiver.getEnv().stop_token, self, cancel);
                    if (self.stop.token().stopRequested()) {
                        // No child was started. Retire their reserved arrivals together.
                        _ = self.remaining.fetchSub(count, .acq_rel);
                    } else {
                        inline for (&self.children) |*child| child.start();
                    }
                    self.finishOne();
                }
                fn Child(comptime i: usize) type {
                    const S = fields.field_types[i];
                    const name = fields.field_names[signatureIndex(Senders, i)];
                    return struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) ex.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.stop.token());
                        }
                        pub fn setValue(self: @This(), values: *const S.Values) void {
                            if (self.op.claim(i)) {
                                self.op.result = .{ .value = if (Values == S.Values) values.* else .{@unionInit(@FieldType(Values, "0"), name, values.*)} };
                                _ = self.op.stop.requestStop();
                            }
                            self.op.finishOne();
                        }
                        pub fn setError(self: @This(), e: anyerror) void {
                            if (self.op.claim(i)) {
                                self.op.result = .{ .err = e };
                                _ = self.op.stop.requestStop();
                            }
                            self.op.finishOne();
                        }
                        pub fn setStopped(self: @This()) void {
                            if (self.op.claim(i)) {
                                self.op.result = .stopped;
                                _ = self.op.stop.requestStop();
                            }
                            self.op.finishOne();
                        }
                    };
                }
                fn claim(self: *Op, index: usize) bool {
                    return self.winner.cmpxchgStrong(count, index, .acq_rel, .acquire) == null;
                }
                fn cancel(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (!retainUnlessDone(&self.remaining)) return;
                    _ = self.stop.requestStop();
                    self.finishOne();
                }
                fn finishOne(self: *Op) void {
                    if (self.remaining.fetchSub(1, .acq_rel) != 1) return;
                    self.parent_stop.deinit();
                    self.stop.deinit();
                    if (self.receiver.getEnv().stop_token.stopRequested()) {
                        self.result = .stopped;
                        self.winner.store(count, .monotonic);
                    }
                    if (has_resources) {
                        return self.cleanupAt(0, true, Publish{ .op = self });
                    }
                    self.receiver.complete(&self.result);
                }

                const Publish = struct {
                    op: *Op,
                    pub fn run(self: @This()) void {
                        self.op.receiver.complete(&self.op.result);
                    }
                };

                fn cleanupAt(self: *Op, comptime i: usize, comptime losing_only: bool, continuation: anytype) void {
                    if (i == count) return continuation.run();
                    const eligible = !losing_only or (hasBorrowedResult(fields.field_types[i].Values) and self.winner.load(.acquire) != i);
                    if (!eligible or self.cleaned[i]) return self.cleanupAt(i + 1, losing_only, continuation);
                    self.cleaned[i] = true;
                    const Continue = struct {
                        op: *Op,
                        after: @TypeOf(continuation),
                        pub fn run(next: @This()) void {
                            next.op.cleanupAt(i + 1, losing_only, next.after);
                        }
                    };
                    ex.cleanupOperation(&self.children[i], Continue{ .op = self, .after = continuation });
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (fields.field_names, 0..) |name, i| {
                @import("../execution/protocol.zig").connectChild(&out.children[i], @field(self.senders, name), Operation(@TypeOf(receiver)).Child(i){ .op = out });
                // Branch completion does not end downstream borrowing of associations.
            }
        }
    };
}
pub fn whenAny(senders: anytype) WhenAny(@TypeOf(senders)) {
    return .{ .senders = senders };
}
