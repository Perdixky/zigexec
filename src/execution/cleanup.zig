//! Cleanup at an operation storage-reuse boundary. Unlike a registry, this
//! follows the statically known child graph and does no work for plain sources.
//! A cleanup hook must detach owned resources before running the continuation:
//! it may reconstruct or destroy every operation visited here.
const std = @import("std");

/// Type-erased inline continuation storage for operations whose `cleanup` must
/// drive an asynchronous teardown sender (such as closing a descriptor) without
/// allocating. Copy out of operation storage before calling `run()`.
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

pub fn cleanupOperation(operation: anytype, continuation: anytype) void {
    const Op = @typeInfo(@TypeOf(operation)).pointer.child;
    if (@hasDecl(Op, "cleanup")) operation.cleanup(continuation) else continuation.run();
}

/// Children are pointers in destruction order. Copy the continuation before
/// entering a child; nothing in operation storage may be read after it runs.
pub fn cleanupOperations(operations: anytype, continuation: anytype) void {
    cleanupAt(operations, 0, continuation);
}

/// Clean up the operations stored in a tuple in field order.
pub fn cleanupOperationTuple(operations: anytype, continuation: anytype) void {
    cleanupAt(operations, 0, continuation);
}

fn cleanupAt(operations: anytype, comptime index: usize, continuation: anytype) void {
    const is_tuple_ptr = @typeInfo(@TypeOf(operations)) == .pointer;
    const Tuple = if (is_tuple_ptr) @typeInfo(@TypeOf(operations)).pointer.child else @TypeOf(operations);
    const fields = @typeInfo(Tuple).@"struct".field_types;
    comptime var next_idx = index;
    inline while (next_idx < fields.len) : (next_idx += 1) {
        const Op = if (is_tuple_ptr) fields[next_idx] else @typeInfo(fields[next_idx]).pointer.child;
        if (@hasDecl(Op, "cleanup")) break;
    }
    if (next_idx == fields.len) return continuation.run();
    comptime var tail_idx = next_idx + 1;
    inline while (tail_idx < fields.len) : (tail_idx += 1) {
        const Op = if (is_tuple_ptr) fields[tail_idx] else @typeInfo(fields[tail_idx]).pointer.child;
        if (@hasDecl(Op, "cleanup")) break;
    }
    if (tail_idx == fields.len) return operations[next_idx].cleanup(continuation);
    const Next = struct {
        operations: @TypeOf(operations),
        continuation: @TypeOf(continuation),
        pub fn run(self: @This()) void {
            cleanupAt(self.operations, tail_idx, self.continuation);
        }
    };
    operations[next_idx].cleanup(Next{ .operations = operations, .continuation = continuation });
}
