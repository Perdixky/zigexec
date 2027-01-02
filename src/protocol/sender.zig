pub fn isFacade(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "inner") and
        T == @import("../execution/sender.zig").Facade(@FieldType(T, "inner"));
}

/// Unwrap the fluent `Sender(Impl)` facade to its concrete implementation type.
pub fn Implementation(comptime S: type) type {
    return if (isFacade(S)) S.Implementation else S;
}

/// A facade forwards declarations, but cannot make an incomplete sender valid.
/// Check only signatures here. The operation depends on the actual receiver.
pub fn isSender(comptime S: type) bool {
    const I = Implementation(S);
    if (@typeInfo(I) != .@"struct") return false;
    if (!@hasDecl(I, "Values") or @TypeOf(I.Values) != type or
        @typeInfo(I.Values) != .@"struct" or !@typeInfo(I.Values).@"struct".is_tuple) return false;
    if (!@hasDecl(I, "Operation") or @typeInfo(@TypeOf(I.Operation)) != .@"fn") return false;
    const op = @typeInfo(@TypeOf(I.Operation)).@"fn";
    if (op.param_types.len != 1 or (op.param_types[0] orelse type) != type or op.return_type != type) return false;
    if (!@hasDecl(I, "connectInto") or @typeInfo(@TypeOf(I.connectInto)) != .@"fn") return false;
    const connect = @typeInfo(@TypeOf(I.connectInto)).@"fn";
    if (connect.param_types.len != 3 or connect.return_type != void) return false;
    if (connect.param_types[1]) |Out| {
        if (@typeInfo(Out) != .pointer or @typeInfo(Out).pointer.size != .one or @typeInfo(Out).pointer.attrs.@"const") return false;
    }
    const Self = connect.param_types[0] orelse I;
    return Self == I or Self == *const I;
}

pub fn isCloneable(comptime S: type) bool {
    const I = Implementation(S);
    if (!isSender(I) or !@hasDecl(I, "clone")) return false;
    return @TypeOf(I.clone) == fn (I) I or @TypeOf(I.clone) == fn (*const I) I;
}

pub fn requireSender(comptime S: type, comptime F: type, comptime stage: []const u8) void {
    if (isSender(S)) return;
    @compileError("zigexec." ++ stage ++ ": " ++ @typeName(F) ++ " must return a sender or !sender (Values, Operation(R), connectInto); got " ++ @typeName(S));
}

/// Connecting consumes the sender slot, even if its receiver is never started.
pub fn Source(comptime Pointer: type) type {
    const ptr = @typeInfo(Pointer);
    if (ptr != .pointer or ptr.pointer.size != .one or ptr.pointer.attrs.@"const")
        @compileError("zigexec.execution.connect.connectInto: pass &sender pointing to a mutable sender variable");
    return ptr.pointer.child;
}

pub fn ValuesOf(comptime S: type) type {
    return S.Values;
}

/// The sole successful value; use ValuesOf for zero or multiple values.
pub fn ValueOf(comptime S: type) type {
    const fields = @typeInfo(S.Values).@"struct".field_types;
    if (fields.len != 1) @compileError("ValueOf requires exactly one value; use ValuesOf for the complete tuple");
    return fields[0];
}

pub fn WaitResult(comptime S: type) type {
    return anyerror!?S.Values;
}

pub fn isSenderContainer(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    const fields = @typeInfo(T).@"struct".field_types;
    if (fields.len == 0) return false;
    inline for (fields) |Field| {
        if (!isSender(Field)) return false;
    }
    return true;
}

pub fn hasRelease(comptime T: type, comptime method: []const u8) bool {
    if (!@hasDecl(T, method) or @TypeOf(@field(T, method)) == @TypeOf(null)) return false;
    if (@TypeOf(@field(T, method)) != fn (*T) void)
        @compileError("zigexec.sender: expected pub fn " ++ method ++ "(self: *Sender) void");
    return true;
}

pub fn hasQuery(comptime T: type, comptime method: []const u8) bool {
    if (!@hasDecl(T, method)) return false;
    const F = @TypeOf(@field(T, method));
    return F == fn (T) bool or F == fn (*const T) bool;
}

/// True when abandoning an unconnected value of type `T` must release
/// pre-connect resources (for example an engaged association or permit).
pub fn senderNeedsDiscard(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (isFacade(T)) return senderNeedsDiscard(T.Implementation);
    if (hasRelease(T, "discard")) return true;
    if (isSender(T)) {
        if (hasRelease(T, "deinit")) return true;
        inline for (@typeInfo(T).@"struct".field_types) |Field| {
            if (isSender(Field) or isSenderContainer(Field)) {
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

/// Flatten the success tuples of a fixed collection in input order.
pub fn AllValues(comptime Senders: type) type {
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
