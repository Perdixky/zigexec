//! Cleanup and pre-connect discard protocols at operation lifecycle boundaries.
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

/// True when `Op` requires a cleanup call. Operations may declare
/// `pub const needs_cleanup: bool` to omit runtime cleanup overhead when
/// wrapping plain senders; otherwise any `cleanup` method opts in.
pub fn needsCleanup(comptime Op: type) bool {
    switch (@typeInfo(Op)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return false,
    }
    if (@hasDecl(Op, "needs_cleanup")) return Op.needs_cleanup;
    return @hasDecl(Op, "cleanup");
}

pub fn cleanupOperation(operation: anytype, continuation: anytype) void {
    const Op = @typeInfo(@TypeOf(operation)).pointer.child;
    if (comptime !needsCleanup(Op)) return continuation.run();
    // Generic hooks can forward even a large continuation synchronously.
    // Only erase it at a boundary that actually stores it.
    if (comptime @typeInfo(@TypeOf(Op.cleanup)).@"fn".param_types[1] == CleanupContinuation) {
        operation.cleanup(CleanupContinuation.fromValue(continuation));
    } else {
        operation.cleanup(continuation);
    }
}

/// Zero-sized unless both `First` and `Second` require cleanup. When both do,
/// stores only a fixed-size 2-word `CleanupContinuation` on the parent
/// operation so sequential cleanup chains never grow with nesting depth.
pub fn PairCleanup(comptime First: type, comptime Second: type) type {
    const first_needs = needsCleanup(First);
    const second_needs = needsCleanup(Second);
    const both = first_needs and second_needs;
    return struct {
        after: if (both) CleanupContinuation else void = if (both) .noop else {},

        pub const needs_cleanup = first_needs or second_needs;

        pub fn run(
            self: *@This(),
            parent: anytype,
            comptime self_field: []const u8,
            comptime first_field: []const u8,
            comptime second_field: []const u8,
            continuation: anytype,
        ) void {
            const Parent = @typeInfo(@TypeOf(parent)).pointer.child;
            if (comptime !both) {
                if (comptime first_needs) {
                    cleanupOperation(&@field(parent, first_field), continuation);
                } else if (comptime second_needs) {
                    cleanupOperation(&@field(parent, second_field), continuation);
                } else {
                    continuation.run();
                }
                return;
            }
            self.after = CleanupContinuation.fromValue(continuation);
            const Resume = struct {
                fn next(p: *Parent) void {
                    const after = @field(p, self_field).after;
                    cleanupOperation(&@field(p, second_field), after);
                }
            };
            cleanupOperation(&@field(parent, first_field), CleanupContinuation.init(parent, Resume.next));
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

/// Zero-sized unless at least two elements in `Tuple` require cleanup.
pub fn TupleCleanup(comptime Tuple: type) type {
    const first = nextCleanup(*Tuple, 0);
    const needs_state = first != null and nextCleanup(*Tuple, first.? + 1) != null;
    return struct {
        after: if (needs_state) CleanupContinuation else void = if (needs_state) .noop else {},

        pub const needs_cleanup = first != null;

        pub fn run(
            self: *@This(),
            parent: anytype,
            comptime self_field: []const u8,
            comptime tuple_field: []const u8,
            continuation: anytype,
        ) void {
            if (comptime !needs_state)
                return cleanupOperations(&@field(parent, tuple_field), continuation);

            self.after = CleanupContinuation.fromValue(continuation);
            const Parent = @typeInfo(@TypeOf(parent)).pointer.child;
            const Steps = struct {
                fn step(comptime i: usize, p: *Parent) void {
                    const op = &@field(p, tuple_field)[i];
                    const next = comptime nextCleanup(*Tuple, i + 1);
                    if (next == null) return cleanupOperation(op, @field(p, self_field).after);
                    const Resume = struct {
                        fn run(owner: *Parent) void {
                            step(next.?, owner);
                        }
                    };
                    cleanupOperation(op, CleanupContinuation.init(p, Resume.run));
                }
            };
            Steps.step(first.?, parent);
        }
    };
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

fn isExpression(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__zigexec_expression");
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
            if (diagnostics.isSender(Field) or isExpression(Field) or isSenderContainer(Field)) {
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
        if (comptime diagnostics.isSender(Field) or isExpression(Field) or isSenderContainer(Field)) {
            discardSender(&@field(sender_ptr, name));
        }
    }
}
