const std = @import("std");
const traits = @import("../detail/completion_traits.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;
const StopBridge = @import("../detail/stop_bridge.zig").StopBridge;
const c = @import("../execution/protocol.zig");

fn AllValues(comptime Senders: type) type {
    var count: usize = 0;
    for (@typeInfo(Senders).@"struct".field_types) |f| count += @typeInfo(f.Values).@"struct".field_types.len;
    var types: [count]type = undefined;
    var i: usize = 0;
    for (@typeInfo(Senders).@"struct".field_types) |f| {
        for (@typeInfo(f.Values).@"struct".field_types) |v| {
            types[i] = v;
            i += 1;
        }
    }
    return @Tuple(&types);
}

fn ChildTuple(comptime Senders: type, comptime Parent: type, comptime results: bool) type {
    const fields = @typeInfo(Senders).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, 0..) |f, i| types[i] = if (results) c.CompletionRef(f.Values) else c.OperationOf(f, Parent.Child(i));
    return @Tuple(&types);
}

pub fn WhenAll(comptime Senders: type) type {
    const V = AllValues(Senders);
    const count = @typeInfo(Senders).@"struct".field_types.len;
    // Like stdexec's zero/single-input overloads: no fan-in, no private stop
    // source, no result copy, and no arrival atomics are needed here.
    if (count <= 1) return struct {
        senders: Senders,
        const Base = if (count == 1) @typeInfo(Senders).@"struct".field_types[0] else @import("../senders/immediate.zig").ImmediateKind(V, .value);
        pub const Values = V;
        pub const can_error = traits.canError(Base);
        pub const one_shot = traits.isOneShot(Base);
        pub fn Operation(comptime R: type) type {
            return c.OperationOf(Base, R);
        }
        pub fn connectInto(self: @This(), out: anytype, receiver: anytype) void {
            const base: Base = if (count == 1) self.senders[0] else .{ .payload = .{} };
            c.connectChild(out, base, receiver);
        }
    };
    return struct {
        senders: Senders,
        pub const Values = V;
        pub const can_error = traits.anyCanError(Senders);
        pub const one_shot = traits.anyOneShot(Senders);
        const Self = @This();
        pub fn Operation(comptime R: type) type {
            return struct {
                receiver: c.TypedReceiver(V, R),
                children: ChildTuple(Senders, Op, false) = undefined,
                cleanup_tuple: c.TupleCleanup(ChildTuple(Senders, Op, false)) = .{},
                output: V = undefined,
                results: ChildTuple(Senders, Op, true) = undefined,
                // The extra reference prevents inline completion from destroying us
                // while the loop is still starting other children.
                bridge: StopBridge(R, count + 1) = .{},
                first_error: std.atomic.Value(usize) = .init(count),
                started: StartGuard = .{},
                const Op = @This();
                pub const needs_cleanup = @TypeOf(@as(Op, undefined).cleanup_tuple).needs_cleanup;
                pub fn cleanup(self: *Op, continuation: anytype) void {
                    self.cleanup_tuple.run(self, "cleanup_tuple", "children", continuation);
                }
                pub fn start(self: *Op) void {
                    self.started.begin();
                    self.bridge.bindParent(self.receiver.getEnv().stop_token, self, requestStop);
                    inline for (&self.children) |*child| child.start();
                    self.finishOne();
                }
                fn Child(comptime i: usize) type {
                    const S = @typeInfo(Senders).@"struct".field_types[i];
                    return struct {
                        op: *Op,
                        pub fn getEnv(self: @This()) c.Env {
                            return self.op.receiver.getEnv().withStopToken(self.op.bridge.token());
                        }
                        pub fn setValue(self: @This(), values: *const S.Values) void {
                            self.op.results[i] = .{ .value = values };
                            self.op.finishOne();
                        }
                        pub fn setError(self: @This(), e: anyerror) void {
                            self.op.results[i] = .{ .err = e };
                            _ = self.op.first_error.cmpxchgStrong(count, i, .monotonic, .monotonic);
                            self.op.bridge.requestStop();
                            self.op.finishOne();
                        }
                        pub fn setStopped(self: @This()) void {
                            self.op.results[i] = .stopped;
                            self.op.bridge.requestStop();
                            self.op.finishOne();
                        }
                    };
                }
                fn requestStop(ctx: *anyopaque) void {
                    const self: *Op = @ptrCast(@alignCast(ctx));
                    if (!self.bridge.forwardStop()) return;
                    self.finishOne();
                }
                fn discardResults(self: *Op) void {
                    inline for (&self.results) |*result| result.discardValue();
                }
                fn finishOne(self: *Op) void {
                    if (!self.bridge.release()) return;
                    self.bridge.deinit();
                    // Acquire all child writes before inspecting their independent slots.
                    const first_error = self.first_error.load(.monotonic);
                    inline for (self.results, 0..) |result, i| {
                        if (first_error == i) {
                            self.discardResults();
                            return self.receiver.setError(result.err);
                        }
                    }
                    inline for (self.results) |result| {
                        if (result == .stopped) {
                            self.discardResults();
                            return self.receiver.setStopped();
                        }
                    }
                    comptime var offset = 0;
                    inline for (self.results) |result| {
                        inline for (result.value.*, 0..) |v, j| self.output[offset + j] = v;
                        offset += @typeInfo(@TypeOf(result.value.*)).@"struct".field_types.len;
                    }
                    self.receiver.setValue(&self.output);
                }
            };
        }
        pub fn connectInto(self: Self, out: anytype, receiver: anytype) void {
            out.* = .{ .receiver = .init(receiver) };
            inline for (self.senders, 0..) |sender, i| c.connectChild(&out.children[i], sender, Operation(@TypeOf(receiver)).Child(i){ .op = out });
        }
    };
}

pub fn whenAll(senders: anytype) WhenAll(@TypeOf(senders)) {
    return .{ .senders = senders };
}
