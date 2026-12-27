//! Reset, cleanup and pre-connect discard at operation lifecycle boundaries.
//!
//! - `discardSender`: releases pre-connect resources owned by an unconnected
//!   sender (such as an engaged scope association, semaphore permit, or pending
//!   accepted socket).
//! - `cleanupOperation`: runs an operation's cleanup hook (including operations
//!   that were connected but never started) and resumes a fixed-size
//!   `CleanupContinuation`.
//!
//! A cleanup hook must detach owned resources before running its continuation:
//! the continuation may reconstruct or destroy every operation visited here.
const std = @import("std");
const diagnostics = @import("../detail/diagnostics.zig");
const StartGuard = @import("../detail/start_guard.zig").StartGuard;

/// Fixed-size (2-word) continuation passed across asynchronous cleanup
/// boundaries. Parent operations store their own outer continuation and pass a
/// pointer to themselves plus a comptime resume function, keeping continuation
/// size O(1) regardless of sender composition depth.
pub const CleanupContinuation = struct {
    raw: usize = 0,
    invoke: *const fn (usize) void = noopInvoke,

    fn noopInvoke(_: usize) void {}

    pub const noop: CleanupContinuation = .{};

    pub fn init(context: anytype, comptime func: fn (@TypeOf(context)) void) CleanupContinuation {
        const Ptr = @TypeOf(context);
        comptime {
            if (@typeInfo(Ptr) != .pointer or @typeInfo(Ptr).pointer.size != .one)
                @compileError("zigexec.cleanup: CleanupContinuation.init expects a single-item pointer");
        }
        return .{
            .raw = @intFromPtr(context),
            .invoke = struct {
                fn call(bits: usize) void {
                    func(@ptrFromInt(bits));
                }
            }.call,
        };
    }

    pub fn fromValue(continuation: anytype) CleanupContinuation {
        const T = @TypeOf(continuation);
        if (T == CleanupContinuation) return continuation;
        if (@sizeOf(T) == 0) {
            return .{
                .raw = 0,
                .invoke = struct {
                    fn call(_: usize) void {
                        var value: T = .{};
                        value.run();
                    }
                }.call,
            };
        }
        if (@sizeOf(T) <= @sizeOf(usize) and @alignOf(T) <= @alignOf(usize)) {
            var bits: usize = 0;
            @memcpy(std.mem.asBytes(&bits)[0..@sizeOf(T)], std.mem.asBytes(&continuation));
            return .{
                .raw = bits,
                .invoke = struct {
                    fn call(raw: usize) void {
                        var value: T = undefined;
                        @memcpy(std.mem.asBytes(&value), std.mem.asBytes(&raw)[0..@sizeOf(T)]);
                        value.run();
                    }
                }.call,
            };
        }
        @compileError("zigexec.cleanup: continuation " ++ @typeName(T) ++ " exceeds pointer size; store state in the operation and pass CleanupContinuation.init(self, resumeFn)");
    }

    pub fn run(self: CleanupContinuation) void {
        self.invoke(self.raw);
    }
};

/// Legacy alias retained for custom callers needing small inline erased storage.
/// Prefer `CleanupContinuation` on asynchronous cleanup boundaries.
pub fn Box(comptime capacity: usize) type {
    return struct {
        storage: [capacity]u8 align(@alignOf(usize)) = undefined,
        invoke: *const fn (*const [capacity]u8) void = undefined,

        pub fn init(continuation: anytype) @This() {
            const T = @TypeOf(continuation);
            if (@sizeOf(T) > capacity)
                @compileError("zigexec.cleanup: continuation exceeds inline cleanup storage");
            if (@alignOf(T) > @alignOf(usize))
                @compileError("zigexec.cleanup: continuation alignment exceeds pointer alignment");
            var self: @This() = .{
                .invoke = struct {
                    fn run(bytes: *const [capacity]u8) void {
                        const value: *const T = @ptrCast(@alignCast(bytes.ptr));
                        value.*.run();
                    }
                }.run,
            };
            if (@sizeOf(T) > 0) @memcpy(self.storage[0..@sizeOf(T)], std.mem.asBytes(&continuation));
            return self;
        }

        pub fn run(self: @This()) void {
            self.invoke(&self.storage);
        }
    };
}

/// Legacy cleanup hooks are conservatively asynchronous. A local deinit
/// releases only state owned by this node, never the receiver or its captures.
pub const DeinitKind = enum {
    none,
    sync,
    async_cleanup,

    pub fn combine(a: DeinitKind, b: DeinitKind) DeinitKind {
        if (a == .async_cleanup or b == .async_cleanup) return .async_cleanup;
        return if (a == .sync or b == .sync) .sync else .none;
    }
};

fn localKind(comptime Op: type) DeinitKind {
    if (@hasDecl(Op, "needs_cleanup") and !Op.needs_cleanup) return .none;
    if (@hasDecl(Op, "deinitAsync") or @hasDecl(Op, "cleanup")) return .async_cleanup;
    return if (@hasDecl(Op, "deinit")) .sync else .none;
}

fn hasPlan(comptime Op: type) bool {
    return @typeInfo(Op) == .@"struct" and @hasDecl(Op, "deinit_children");
}

pub fn deinitKind(comptime Op: type) DeinitKind {
    switch (@typeInfo(Op)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return .none,
    }
    if (@hasDecl(Op, "deinit_kind")) return Op.deinit_kind;
    if (comptime hasPlan(Op)) return LifecyclePlan(Op, .deinit).kind;
    return localKind(Op);
}

pub fn needsCleanup(comptime Op: type) bool {
    return deinitKind(Op) != .none;
}

fn hasStartGuard(comptime Op: type) bool {
    return std.debug.runtime_safety and @typeInfo(Op) == .@"struct" and
        @hasField(Op, "started") and @FieldType(Op, "started") == StartGuard;
}

fn localResetKind(comptime Op: type) DeinitKind {
    if (!@hasDecl(Op, "reset")) return if (hasStartGuard(Op)) .sync else .none;
    const hook = @typeInfo(@TypeOf(Op.reset));
    if (hook == .@"fn") {
        const params = hook.@"fn".param_types;
        if (params.len != 0 and params[0] == *Op and hook.@"fn".return_type == void) {
            if (params.len == 1) return .sync;
            if (params.len == 2 and (params[1] == CleanupContinuation or params[1] == null))
                return .async_cleanup;
        }
    }
    @compileError("zigexec.repeat: expected pub fn reset(self: *Op) void");
}

/// Reset is independent of destruction. In particular, having a deinit hook
/// does not add any work to the loop.
pub fn resetKind(comptime Op: type) DeinitKind {
    switch (@typeInfo(Op)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return .none,
    }
    if (comptime hasPlan(Op)) return LifecyclePlan(Op, .reset).kind;
    return localResetKind(Op);
}

fn resetLocal(op: anytype, after: CleanupContinuation) void {
    const Op = @TypeOf(op.*);
    if (comptime hasStartGuard(Op)) op.started.reset();
    if (comptime @hasDecl(Op, "reset")) {
        if (comptime localResetKind(Op) == .async_cleanup) return op.reset(after);
        op.reset();
    }
    after.run();
}

pub fn resetOperation(operation: anytype, after: CleanupContinuation) void {
    const Op = @TypeOf(operation.*);
    if (comptime resetKind(Op) == .none) return after.run();
    if (comptime hasPlan(Op)) return LifecyclePlan(Op, .reset).run(operation, after);
    resetLocal(operation, after);
}

pub inline fn resetOperationSync(operation: anytype) void {
    if (comptime resetKind(@TypeOf(operation.*)) == .async_cleanup)
        @compileError("zigexec.repeat: asynchronous reset requires a continuation");
    resetOperation(operation, .noop);
}

fn cleanupLocal(op: anytype, after: anytype) void {
    const Op = @TypeOf(op.*);
    switch (comptime localKind(Op)) {
        .none => after.run(),
        .sync => {
            op.deinit();
            after.run();
        },
        .async_cleanup => {
            const hook = if (@hasDecl(Op, "deinitAsync")) Op.deinitAsync else Op.cleanup;
            if (comptime @typeInfo(@TypeOf(hook)).@"fn".param_types[1] == CleanupContinuation)
                hook(op, CleanupContinuation.fromValue(after))
            else
                hook(op, after);
        },
    }
}

pub fn cleanupOperation(operation: anytype, continuation: anytype) void {
    const Op = @TypeOf(operation.*);
    if (comptime !needsCleanup(Op)) return continuation.run();
    if (comptime hasPlan(Op)) return LifecyclePlan(Op, .deinit).run(operation, continuation);
    cleanupLocal(operation, continuation);
}

/// Reset and final cleanup cannot overlap. Share their continuation slot,
/// and omit it when neither traversal can suspend before its last step.
pub fn DeinitStorage(comptime children: anytype) type {
    const Storage = struct { after: CleanupContinuation = .noop };
    var cleaning = false;
    var resetting = false;
    inline for (children) |Child| {
        const explicit = @TypeOf(Child) == DeinitKind;
        const d = if (explicit) Child else deinitKind(Child);
        const r = if (explicit) Child else resetKind(Child);
        if ((cleaning and d != .none) or (resetting and r != .none)) return Storage;
        cleaning = cleaning or d == .async_cleanup;
        resetting = resetting or r == .async_cleanup;
    }
    return struct {};
}

/// Visit the local hook, then only declared children in retirement order.
/// Compile out empty steps, including tuple elements, in both traversals.
fn LifecyclePlan(comptime Parent: type, comptime action: enum { deinit, reset }) type {
    const fields = Parent.deinit_children;
    const kindOf = if (action == .reset) resetKind else deinitKind;
    const local = if (action == .reset) resetLocal else cleanupLocal;
    const visit = if (action == .reset) resetOperation else cleanupOperation;
    const Step = struct {
        field: ?[]const u8 = null,
        index: ?usize = null,
        kind: DeinitKind,

        fn run(comptime self: @This(), parent: *Parent, after: anytype) void {
            const name = self.field orelse return local(parent, after);
            const child = &@field(parent, name);
            if (self.index) |i| return visit(&child[i], after);
            visit(child, after);
        }
    };
    @setEvalBranchQuota(10000);
    const steps = blk: {
        var list: []const Step = &.{};
        const own = if (action == .reset) localResetKind(Parent) else localKind(Parent);
        if (own != .none) list = list ++ [_]Step{.{ .kind = own }};
        for (fields, 0..) |name, i| {
            for (0..i) |j| {
                if (std.mem.eql(u8, name, fields[j])) @compileError("zigexec.DeinitPlan: repeated child " ++ name);
            }
            const T = @FieldType(Parent, name);
            if (comptime @typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple) {
                for (@typeInfo(T).@"struct".field_types, 0..) |Child, j| {
                    const k = kindOf(Child);
                    if (k != .none) list = list ++ [_]Step{.{ .field = name, .index = j, .kind = k }};
                }
            } else {
                const k = kindOf(T);
                if (k != .none) list = list ++ [_]Step{.{ .field = name, .kind = k }};
            }
        }
        break :blk list;
    };
    const save = blk: {
        for (steps, 0..) |step, i| if (step.kind == .async_cleanup and i + 1 < steps.len) break :blk true;
        break :blk false;
    };
    return struct {
        pub const kind: DeinitKind = if (steps.len == 0) .none else if (save or steps[steps.len - 1].kind == .async_cleanup) .async_cleanup else .sync;

        fn run(parent: *Parent, after: anytype) void {
            if (save) parent.deinit_state.after = CleanupContinuation.fromValue(after);
            advance(0, parent, if (save) parent.deinit_state.after else after);
        }

        fn advance(comptime i: usize, parent: *Parent, after: anytype) void {
            if (i == steps.len) return after.run();
            if (i + 1 == steps.len) return steps[i].run(parent, after);
            if (steps[i].kind == .sync) {
                steps[i].run(parent, CleanupContinuation.noop);
                return advance(i + 1, parent, after);
            }
            const Resume = struct {
                fn next(p: *Parent) void {
                    advance(i + 1, p, p.deinit_state.after);
                }
            };
            steps[i].run(parent, CleanupContinuation.init(parent, Resume.next));
        }
    };
}

// Accept both a pointer to a tuple of operations and a tuple of pointers.
// All scanning is comptime, including the skip over cleanup-free children.
fn nextCleanup(comptime Ops: type, comptime start: usize) ?usize {
    const by_ref = @typeInfo(Ops) == .pointer;
    const Tuple = if (by_ref) @typeInfo(Ops).pointer.child else Ops;
    const fields = @typeInfo(Tuple).@"struct".field_types;
    for (fields[start..], start..) |Field, i| {
        const Op = if (by_ref) Field else @typeInfo(Field).pointer.child;
        if (needsCleanup(Op)) return i;
    }
    return null;
}

/// Clean up in order. For hooks that store their continuation before the
/// final step, use cleanupSequence to provide stable continuation storage.
pub fn cleanupOperations(operations: anytype, continuation: anytype) void {
    cleanupAt(operations, 0, continuation, {});
}

pub const cleanupOperationTuple = cleanupOperations;

/// Owns the pointer tuple and final callback across asynchronous cleanups.
/// Keep the sequence at its final address from start() until the callback.
pub fn CleanupSequence(comptime Operations: type, comptime After: type) type {
    return struct {
        operations: Operations,
        after: After,

        pub fn start(self: *@This()) void {
            cleanupAt(self.operations, 0, CleanupContinuation.init(self, finish), self);
        }
        fn finish(self: *@This()) void {
            const after = self.after;
            after.run();
        }
    };
}

pub fn cleanupSequence(operations: anytype, after: anytype) CleanupSequence(@TypeOf(operations), @TypeOf(after)) {
    return .{ .operations = operations, .after = after };
}

fn cleanupAt(operations: anytype, comptime index: usize, continuation: anytype, sequence: anytype) void {
    const Ops = @TypeOf(operations);
    const index_to_clean = comptime nextCleanup(Ops, index);
    if (index_to_clean == null) return continuation.run();
    const i = index_to_clean.?;
    const next_op = if (@typeInfo(Ops) == .pointer) &operations[i] else operations[i];
    const tail = comptime nextCleanup(Ops, i + 1);
    if (tail == null) return cleanupOperation(next_op, continuation);
    if (@TypeOf(sequence) != void) {
        const Resume = struct {
            fn next(seq: @TypeOf(sequence)) void {
                cleanupAt(seq.operations, tail.?, CleanupContinuation.init(seq, @TypeOf(seq.*).finish), seq);
            }
        };
        return cleanupOperation(next_op, CleanupContinuation.init(sequence, Resume.next));
    }
    const Next = struct {
        operations: @TypeOf(operations),
        continuation: @TypeOf(continuation),
        pub fn run(self: @This()) void {
            cleanupAt(self.operations, tail.?, self.continuation, {});
        }
    };
    cleanupOperation(next_op, Next{ .operations = operations, .continuation = continuation });
}

fn isSenderContainer(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    const fields = @typeInfo(T).@"struct".field_types;
    if (fields.len == 0) return false;
    inline for (fields) |Field| {
        if (!diagnostics.isSender(Field)) return false;
    }
    return true;
}

/// True when abandoning an unconnected value of type `T` must release
/// pre-connect resources (for example an engaged association or permit).
pub fn senderNeedsDiscard(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (@hasDecl(T, "__zigexec_facade")) return senderNeedsDiscard(T.Implementation);
    if (@hasDecl(T, "needs_discard")) return T.needs_discard;
    if (@hasDecl(T, "discard")) return true;
    if (diagnostics.isSender(T)) {
        if (@hasDecl(T, "deinit")) return true;
        inline for (@typeInfo(T).@"struct".field_types) |Field| {
            if (diagnostics.isSender(Field) or isSenderContainer(Field)) {
                if (senderNeedsDiscard(Field)) return true;
            }
        }
        return false;
    }
    if (isSenderContainer(T)) {
        inline for (@typeInfo(T).@"struct".field_types) |Field| {
            if (senderNeedsDiscard(Field)) return true;
        }
        return false;
    }
    return false;
}

/// A destructive slot may keep a copy only when connecting this value
/// transfers no resources. A variant owns just its active alternative.
pub fn transfersResources(sender: anytype) bool {
    const T = @TypeOf(sender);
    if (comptime !senderNeedsDiscard(T)) return false;
    if (comptime @hasDecl(T, "__zigexec_facade")) return transfersResources(sender.inner);
    if (comptime @hasDecl(T, "transfersResources")) return sender.transfersResources();
    if (comptime @hasDecl(T, "discard") or @hasDecl(T, "deinit")) return true;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (comptime diagnostics.isSender(Field) or isSenderContainer(Field)) {
            if (transfersResources(@field(sender, name))) return true;
        }
    }
    return false;
}

/// Release any pre-connect resources held by an unconnected sender (or sender
/// container / deferred expression). Comptime no-op for plain senders.
pub fn discardSender(sender_ptr: anytype) void {
    const T = @typeInfo(@TypeOf(sender_ptr)).pointer.child;
    if (comptime !senderNeedsDiscard(T)) return;
    if (comptime @hasDecl(T, "__zigexec_facade")) {
        discardSender(&sender_ptr.inner);
        return;
    }
    if (comptime @hasDecl(T, "discard")) {
        sender_ptr.discard();
        return;
    }
    if (comptime diagnostics.isSender(T) and @hasDecl(T, "deinit")) {
        sender_ptr.deinit();
        return;
    }
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (comptime diagnostics.isSender(Field) or isSenderContainer(Field)) {
            discardSender(&@field(sender_ptr, name));
        }
    }
}
