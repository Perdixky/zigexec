//! First completion wins; cancel peers and retire every branch before forwarding.
const std = @import("std");
const traits = @import("../detail/completion_traits.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const c = @import("../execution/protocol.zig");
const hasBorrowedResult = @import("../execution/borrowed_result.zig").contains;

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
    for (fields, 0..) |S, i| types[i] = c.OperationOf(S, Parent.Child(i));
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
        pub const can_error = traits.anyCanError(Senders);
        pub const one_shot = traits.anyOneShot(Senders);
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: c.TypedReceiver(Values, R),
                children: Operations(Senders, Op) = undefined,
                cleanup_tuple: if (has_resources) void else c.TupleCleanup(Operations(Senders, Op)) = if (has_resources) {} else .{},
                cleanup_after: if (has_resources) c.CleanupContinuation else void = if (has_resources) .noop else {},
                bridge: StopBridge(R, count + 1) = .{},
                winner: std.atomic.Value(usize) = .init(count),
                result: c.Completion(Values) = undefined,
                started: StartGuard = .{},
                cleaned: if (has_resources) [count]bool else void = if (has_resources) @splat(false) else {},
                const Op = @This();
                pub const needs_cleanup = if (has_resources) true else @TypeOf(@as(Op, undefined).cleanup_tuple).needs_cleanup;
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    if (comptime has_resources) {
                        self.cleanup_after = c.CleanupContinuation.fromValue(continuation);
                        self.cleanupAt(0, false);
                    } else {
                        self.cleanup_tuple.run(self, "cleanup_tuple", "children", continuation);
                    }
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.bridge.bindParent(self.receiver.getEnv().stop_token, self, cancel);
                    if (self.bridge.token().stopRequested()) {
                        // No child was started. Retire their reserved arrivals together.
                        self.result = .stopped;
                        self.bridge.discardRemaining(count);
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
                        pub fn getEnv(self: @This()) c.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), values: *const S.Values) void {
                            if (self.op.claim(i)) {
                                self.op.result = .{ .value = if (Values == S.Values) values.* else .{@unionInit(@FieldType(Values, "0"), name, values.*)} };
                                self.op.bridge.requestStop();
                            } else {
                                c.discardOwned(values);
                            }
                            self.op.finishOne();
                        }
                        pub fn setError(self: @This(), e: anyerror) void {
                            if (self.op.claim(i)) {
                                self.op.result = .{ .err = e };
                                self.op.bridge.requestStop();
                            }
                            self.op.finishOne();
                        }
                        pub fn setStopped(self: @This()) void {
                            if (self.op.claim(i)) {
                                self.op.result = .stopped;
                                self.op.bridge.requestStop();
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
                    if (!self.bridge.forwardStop()) return;
                    self.finishOne();
                }
                fn finishOne(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.bridge.deinit();
                    if (self.receiver.getEnv().stop_token.stopRequested()) {
                        self.result.discardValue();
                        self.result = .stopped;
                        self.winner.store(count, .monotonic);
                    }
                    if (comptime has_resources) {
                        self.cleanup_after = c.CleanupContinuation.init(self, publishResult);
                        return self.cleanupAt(0, true);
                    }
                    self.receiver.complete(&self.result);
                }

                fn publishResult(self: *Op) void {
                    self.receiver.complete(&self.result);
                }

                fn cleanupAt(self: *Op, comptime i: usize, comptime losing_only: bool) void {
                    if (i == count) {
                        const after = self.cleanup_after;
                        after.run();
                        return;
                    }
                    const eligible = !losing_only or (hasBorrowedResult(fields.field_types[i].Values) and self.winner.load(.acquire) != i);
                    if (!eligible or self.cleaned[i]) return self.cleanupAt(i + 1, losing_only);
                    self.cleaned[i] = true;
                    const Resume = struct {
                        fn next(op: *Op) void {
                            op.cleanupAt(i + 1, losing_only);
                        }
                    };
                    c.cleanupOperation(&self.children[i], c.CleanupContinuation.init(self, Resume.next));
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (fields.field_names, 0..) |name, i| {
                c.connectChild(&out.children[i], @field(self.senders, name), Operation(@TypeOf(receiver)).Child(i){ .op = out });
                // Branch completion does not end downstream borrowing of associations.
            }
        }
    };
}
pub fn whenAny(senders: anytype) WhenAny(@TypeOf(senders)) {
    return .{ .senders = senders };
}
