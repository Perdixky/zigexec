//! Operation signatures and the optional reset/deinit sender contract.
const sender_protocol = @import("sender.zig");

pub const Hook = enum { reset, deinit };
const Empty = @Tuple(&.{});

fn hasDecl(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}

// Generic operations use a null function alias when a specialization has
// nothing to forward. Ordinary operations can simply omit the declaration.
pub fn declared(comptime Op: type, comptime hook: Hook) bool {
    const name = @tagName(hook);
    return hasDecl(Op, name) and @TypeOf(@field(Op, name)) != @TypeOf(null);
}

fn signature(comptime Op: type, comptime action: Hook) ?type {
    if (!declared(Op, action)) return null;
    const info = @typeInfo(@TypeOf(@field(Op, @tagName(action))));
    if (info != .@"fn") return null;
    const params = info.@"fn".param_types;
    if (params.len != 1 or params[0] != *Op) return null;
    const T = info.@"fn".return_type orelse return null;
    return if (T == void or sender_protocol.isSender(T)) T else null;
}

fn validHook(comptime Op: type, comptime action: Hook) bool {
    const T = signature(Op, action) orelse return false;
    return T == void or T.Values == Empty;
}

fn hasStart(comptime Op: type) bool {
    return hasDecl(Op, "start") and @TypeOf(Op.start) == fn (*Op) void;
}

pub fn isOperation(comptime Node: type) bool {
    const Op = RawType(Node);
    if (!hasStart(Op)) return false;
    inline for (.{ Hook.reset, Hook.deinit }) |action| {
        if (declared(Op, action) and !validHook(Op, action)) return false;
    }
    return !hasDecl(Op, "deinitAsync") and !hasDecl(Op, "cleanup");
}

pub fn HookResult(comptime Node: type, comptime action: Hook) type {
    const Op = RawType(Node);
    const name = @tagName(action);
    if (action == .deinit and (hasDecl(Op, "deinitAsync") or hasDecl(Op, "cleanup")))
        @compileError("zigexec: replace the removed cleanup hook with deinit(self: *Op) returning void or an empty sender");
    if (!declared(Op, action)) return void;
    const T = signature(Op, action) orelse
        @compileError("zigexec." ++ name ++ ": expected pub fn " ++ name ++ "(self: *Op) void or a sender returning an empty tuple");
    if (T != void and T.Values != Empty)
        @compileError("zigexec." ++ name ++ ": lifecycle sender must complete with an empty tuple");
    return T;
}

pub fn requireSuccess(comptime hook: Hook, comptime Result: type) void {
    if (@import("../meta.zig").canError(Result))
        @compileError("zigexec." ++ @tagName(hook) ++ ": handle lifecycle sender errors before returning it");
}

const cleanup = @import("../execution/cleanup.zig");

/// Specialize only on a concrete receiver. Sender hooks need the original
/// target during cleanup, even when another receiver drives that cleanup.
pub fn OperationOf(comptime S: type, comptime R: type) type {
    if (!sender_protocol.isSender(S))
        @compileError("zigexec.execution.connect.connectInto: expected a sender with Values, Operation(R) and connectInto");
    const Op = sender_protocol.Implementation(S).Operation(R);
    if (isManaged(Op)) return Op;
    if (!hasStart(Op))
        @compileError("zigexec.operation: expected pub fn start(self: *Op) void");
    const Deinit = HookResult(Op, .deinit);
    const Reset = HookResult(Op, .reset);
    return if (Deinit == void and Reset == void) Op else cleanup.Managed(Op, R);
}

/// Internal children can be started independently of their enclosing
/// connection. Keep the checked receiver in the existing lifecycle node.
pub fn ChildOf(comptime S: type, comptime R: type) type {
    if (!@import("builtin").optimize.runtimeSafety()) return OperationOf(S, R);
    const Target = @import("../execution/receiver.zig").ChildReceiver(S.Values, R);
    const Op = OperationOf(S, *Target);
    return cleanup.ManagedNode(RawType(Op), Target, true);
}

fn isNode(comptime T: type, comptime checked: bool) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "inner") and @hasField(T, "target") and
        T == cleanup.ManagedNode(@FieldType(T, "inner"), @FieldType(T, "target"), checked);
}

pub fn isCheckedChild(comptime T: type) bool {
    return @import("builtin").optimize.runtimeSafety() and isNode(T, true);
}

pub fn isManaged(comptime T: type) bool {
    return isNode(T, false) or isCheckedChild(T);
}

pub fn RawType(comptime T: type) type {
    return if (isManaged(T)) @FieldType(T, "inner") else T;
}

/// True for both synchronous and sender-returning cleanup.
pub fn hasDeinit(comptime Node: type) bool {
    return comptime validHook(RawType(Node), .deinit);
}

pub fn hasReset(comptime Node: type) bool {
    return comptime validHook(RawType(Node), .reset);
}

pub fn anyHook(comptime children: []const type, comptime hook: Hook) bool {
    const check = if (hook == .reset) hasReset else hasDeinit;
    for (children) |Child| if (check(Child)) return true;
    return false;
}
