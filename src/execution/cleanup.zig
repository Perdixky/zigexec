//! Cleanup at an operation storage-reuse boundary. Unlike a registry, this
//! follows the statically known child graph and does no work for plain sources.
//! A cleanup hook must detach owned resources before running the continuation:
//! it may reconstruct or destroy every operation visited here.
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
    const Next = struct {
        operations: @TypeOf(operations),
        continuation: @TypeOf(continuation),
        pub fn run(self: @This()) void {
            cleanupAt(self.operations, next_idx + 1, self.continuation);
        }
    };
    operations[next_idx].cleanup(Next{ .operations = operations, .continuation = continuation });
}
