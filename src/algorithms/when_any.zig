//! First completion wins; cancel peers and retire every branch before forwarding.
const std = @import("std");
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

fn Operations(comptime Senders: type, comptime Parent: type) type {
    const fields = @typeInfo(Senders).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |S, i| {
        types[i] = if (hasBorrowedResult(S.Values)) c.RetiringChild(S, Parent.Child(i)) else c.OperationOf(S, Parent.Child(i));
    }
    return @Tuple(&types);
}

pub fn WhenAny(comptime Senders: type) type {
    validate(Senders);
    const fields = @typeInfo(Senders).@"struct";
    const count = fields.field_types.len;
    const Success = @import("../detail/alternatives.zig").Success(fields);
    const has_resources = blk: {
        for (fields.field_types) |S| if (hasBorrowedResult(S.Values)) break :blk true;
        break :blk false;
    };
    return struct {
        senders: Senders,
        pub const Values = Success.Values;
        pub fn Operation(comptime R: type) type {
            return struct {
                pub const deinit_children = .{"children"};
                receiver: c.TypedReceiver(Values, R),
                children: Operations(Senders, Op) = undefined,
                deinit_state: c.DeinitStorage(@typeInfo(Operations(Senders, Op)).@"struct".field_types) = .{},
                bridge: StopBridge(R, count + 1) = .{},
                winner: std.atomic.Value(usize) = .init(count),
                result: c.TypedReceiver(Values, R).Pending(false) = undefined,
                started: StartGuard = .{},
                const Op = @This();

                pub fn reset(self: *Op) void {
                    self.bridge = .{};
                    self.winner.store(count, .monotonic);
                }

                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.bridge.bindParent(self.receiver.getEnv(), self, cancel);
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
                    return struct {
                        pub const __zigexec_repeated = c.isRepeated(R);
                        op: *Op,
                        pub fn getEnv(self: @This()) c.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), outcome: anytype) void {
                            const values = outcome catch |e| {
                                if (self.op.claim(i)) {
                                    self.op.result = .{ .err = .init(e) };
                                    self.op.bridge.requestStop();
                                }
                                self.op.finishOne();
                                return;
                            };
                            if (self.op.claim(i)) {
                                self.op.result = .{ .value = Success.pack(values) };
                                self.op.bridge.requestStop();
                            } else {
                                c.discardOwned(values);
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
                    if (comptime has_resources) return self.retireLosers(0);
                    self.result.deliver(self.receiver);
                }

                // The winner stays connected until its borrowed value has
                // been consumed. Only losing borrowed resources retire now.
                fn retireLosers(self: *Op, comptime i: usize) void {
                    if (i == count) return self.result.deliver(self.receiver);
                    if (comptime !hasBorrowedResult(fields.field_types[i].Values)) return self.retireLosers(i + 1);
                    if (self.winner.load(.acquire) == i) return self.retireLosers(i + 1);
                    const Resume = struct {
                        fn next(op: *Op) void {
                            op.retireLosers(i + 1);
                        }
                    };
                    self.children[i].retire(c.CleanupContinuation.init(self, Resume.next));
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (fields.field_names, 0..) |name, i| {
                const r = Operation(@TypeOf(receiver)).Child(i){ .op = out };
                if (comptime hasBorrowedResult(fields.field_types[i].Values)) {
                    out.children[i] = .{};
                    out.children[i].connect(@field(self.senders, name), r);
                } else c.connectChild(&out.children[i], @field(self.senders, name), r);
            }
        }
    };
}
pub fn whenAny(senders: anytype) WhenAny(@TypeOf(senders)) {
    return .{ .senders = senders };
}
