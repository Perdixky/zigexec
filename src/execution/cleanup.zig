//! Reset, cleanup and pre-connect discard at operation lifecycle boundaries.
//!
//! - `discardSender`: releases pre-connect resources owned by an unconnected
//!   sender (such as an engaged scope association, semaphore permit, or pending
//!   accepted socket).
//! - `reset` and `deinit` return void or an empty sender. Their lifetimes
//!   never overlap, so only the larger connected sender needs storage.
//! - A cleanup visitor also runs on connected but unstarted operations.
//!   Its receiver may reconstruct or destroy every node just visited.
const safety = @import("builtin").optimize.runtimeSafety();
const sender_protocol = @import("../protocol/sender.zig");
const isSenderContainer = sender_protocol.isSenderContainer;
const contract = @import("../protocol/operation.zig");
const Hook = contract.Hook;
const isManaged = contract.isManaged;
const declared = contract.declared;
const RawType = contract.RawType;
const HookResult = contract.HookResult;
const receiver_contract = @import("../protocol/receiver.zig");
const receiver = @import("receiver.zig");
const tokens = @import("../protocol/stop_token.zig");
const environment = @import("../protocol/environment.zig");
const Empty = @Tuple(&.{});

/// Probe the lifecycle hook without borrowing a concrete parent operation.
/// Some senders reference completion methods through task function pointers.
pub fn cleanupMaySuspend(comptime S: type, comptime E: type) bool {
    if (E == void) {
        // Sampling a couple of environments cannot prove this for all typed
        // schedulers. Only use unconditional facts from the implementation.
        const Impl = sender_protocol.Implementation(S);
        return !@hasDecl(Impl, "__zigexec_sync_cleanup") or !Impl.__zigexec_sync_cleanup;
    }
    return DeinitResult(contract.OperationOf(S, *LifecycleProbe(E, false))) != void;
}

pub fn LifecycleProbe(comptime E: type, comptime repeated: bool) type {
    return struct {
        pub const __zigexec_repeated = repeated;
        pub fn getEnv(_: *@This()) E {
            unreachable;
        }
        pub fn setValue(_: *@This(), _: anytype) void {
            unreachable;
        }
        pub fn setStopped(_: *@This()) void {
            unreachable;
        }
    };
}

// Hooks own the retired operation and may query its original environment
// through completed parents. Scope this permission to the actual hook call
// or environment lookup, never to the lifetime of a pending cleanup sender.
threadlocal var in_hook: bool = false;

pub fn inLifecycleHook() bool {
    return safety and !@inComptime() and in_hook;
}

fn callHook(comptime call: anytype, arg: anytype) @TypeOf(call(arg)) {
    if (!safety or @inComptime()) return call(arg);
    const previous = in_hook;
    in_hook = true;
    defer in_hook = previous;
    return call(arg);
}

fn hookEnv(node: anytype) receiver_contract.EnvOf(@FieldType(@TypeOf(node.*), "target")) {
    return node.target.getEnv();
}

pub fn nodePtr(ptr: anytype) *RawType(@TypeOf(ptr.*)) {
    return if (comptime isManaged(@TypeOf(ptr.*))) &ptr.inner else ptr;
}

/// A sender hook observes the receiver of the original connection even if
/// the cleanup sender is later started in a different environment.
pub fn Managed(comptime Op: type, comptime R: type) type {
    return ManagedNode(Op, R, false);
}

/// Share the same storage for the original receiver and child state checks.
pub fn ManagedNode(comptime Op: type, comptime R: type, comptime checked_child: bool) type {
    return struct {
        inner: Op,
        target: R,
        pub fn start(self: *@This()) void {
            if (checked_child) {
                self.target.pinned.assertUnchanged();
                // A reusable child may have no reset hook at all.
                self.target.status.assertOneOf(&.{ .ready, .completed });
                self.target.status.transition(.started);
            }
            self.inner.start();
        }
    };
}

fn invoke(node: anytype, comptime hook: Hook) HookResult(@TypeOf(node.*), hook) {
    const Node = @TypeOf(node.*);
    if (comptime contract.isCheckedChild(Node)) {
        node.target.pinned.assertUnchanged();
        // A branch may have been skipped, or its parent never started.
        node.target.status.assertOneOf(&.{ .ready, .completed });
        node.target.status.transition(if (hook == .deinit) .retired else .ready);
    }
    const op = nodePtr(node);
    const Op = @TypeOf(op.*);
    if (comptime declared(Op, hook)) return callHook(@field(Op, @tagName(hook)), op);
    if (comptime hook == .deinit and @typeInfo(Op) == .@"struct" and @hasDecl(Op, "__zigexec_retire"))
        op.__zigexec_retire();
}

/// Explicitly opt into forwarding either hook to the single child field.
/// Operations with local work implement that hook themselves.
pub fn ForwardChild(comptime Op: type) type {
    const Child = @FieldType(Op, "child");
    return struct {
        pub const deinit = if (contract.hasDeinit(Child)) release else null;
        pub const reset = if (contract.hasReset(Child)) prepare else null;

        fn release(self: *Op) DeinitResult(Child) {
            return cleanupOperation(&self.child);
        }
        fn prepare(self: *Op) ResetResult(Child) {
            return resetOperation(&self.child);
        }
    };
}

const fluent = @import("sender.zig");

/// Run only the operations supplied by the caller, in order. The selector
/// can skip inactive alternatives. A sender owns one stable slot shared by
/// all its steps and waits for each hook's own cleanup before reusing it.
pub fn Visit(comptime Context: type, comptime hook: Hook, comptime children: []const type, comptime select: anytype) type {
    // Pass the types through a comptime function. Embedding every child type
    // in each nested receiver's name makes deep chains generate huge DWARF
    // strings even though only one child is active at a time.
    return Ordered(hook, select, struct {
        fn operands() Operands {
            return .{ .Context = Context, .children = children };
        }
    }.operands);
}

const Operands = struct { Context: type, children: []const type };

fn Ordered(comptime hook: Hook, comptime select: anytype, comptime operands: fn () Operands) type {
    const Context = operands().Context;
    const children = operands().children;
    const has_sender = blk: {
        for (children) |Child| if (HookResult(Child, hook) != void) break :blk true;
        break :blk false;
    };
    return struct {
        pub const Result = if (has_sender) fluent.Sender(Work) else void;

        pub fn run(context: Context) @This().Result {
            if (has_sender) return .{ .inner = .{ .context = context } };
            inline for (0..children.len) |i| {
                if (select(context, i)) |node| invoke(node, hook);
            }
        }

        const Work = struct {
            context: Context,
            pub const Values = Empty;

            pub fn connectInto(self: Work, out: anytype, target: anytype) void {
                out.* = .{ .context = self.context, .target = .init(target) };
            }

            pub fn Operation(comptime R: type) type {
                return struct {
                    context: Context,
                    target: receiver.Receiver(Empty, R),
                    active: Storage = undefined,
                    const Self = @This();
                    const Storage = blk: {
                        var fields: [children.len]type = undefined;
                        for (children, 0..) |Child, i| fields[i] = if (HookResult(Child, hook) != void) Active(i) else void;
                        break :blk @Union(.auto, null, @typeInfo(@Tuple(&fields)).@"struct".field_names, &fields, &@splat(.{}));
                    };

                    pub fn start(self: *Self) void {
                        self.advance(0);
                    }

                    fn advance(self: *Self, comptime i: usize) void {
                        if (i == children.len) return self.target.setValue(Empty{});
                        if (select(self.context, i)) |node| {
                            if (comptime HookResult(children[i], hook) == void) {
                                invoke(node, hook);
                            } else {
                                const name = @typeInfo(Storage).@"union".field_names[i];
                                self.active = @unionInit(Storage, name, undefined);
                                const step = &@field(self.active, name);
                                step.owner = self;
                                if (comptime isManaged(children[i])) step.node = node;
                                receiver.connectChild(&step.work, invoke(node, hook), step);
                                return step.work.start();
                            }
                        }
                        self.advance(i + 1);
                    }

                    fn Active(comptime i: usize) type {
                        const Node = children[i];
                        const S = HookResult(Node, hook);
                        return struct {
                            owner: *Self,
                            node: if (isManaged(Node)) *Node else void,
                            work: Op,
                            cleanup: Cleanup(Op, Self, finished) = undefined,
                            const Op = contract.ChildOf(S, *@This());

                            pub fn getEnv(self: *@This()) if (isManaged(Node))
                                environment.WithToken(receiver_contract.EnvOf(@FieldType(Node, "target")), tokens.NeverStopToken)
                            else
                                environment.UnstoppableEnv {
                                if (comptime isManaged(Node))
                                    return callHook(hookEnv, self.node).withStopToken(tokens.NeverStopToken{});
                                return .{};
                            }
                            pub fn setValue(self: *@This(), result: anytype) void {
                                comptime contract.requireSuccess(hook, @TypeOf(result));
                                const values: error{}!Empty = result;
                                _ = values catch unreachable;
                                self.cleanup.start(&self.work, self.owner);
                            }
                            fn finished(owner: *Self) void {
                                owner.advance(i + 1);
                            }
                            pub fn setStopped(_: *@This()) void {
                                @panic("zigexec: lifecycle sender must not complete stopped");
                            }
                        };
                    }
                };
            }
        };
    };
}

fn Single(comptime Node: type, comptime hook: Hook) type {
    return Visit(*Node, hook, &.{Node}, struct {
        fn get(node: *Node, comptime _: usize) ?*Node {
            return node;
        }
    }.get);
}

fn Result(comptime Node: type, comptime hook: Hook) type {
    return if (HookResult(Node, hook) == void) void else Single(Node, hook).Result;
}

fn visit(node: anytype, comptime hook: Hook) Result(@TypeOf(node.*), hook) {
    const Node = @TypeOf(node.*);
    if (comptime HookResult(Node, hook) == void) return invoke(node, hook);
    return Single(Node, hook).run(node);
}

pub fn DeinitResult(comptime Node: type) type {
    return Result(Node, .deinit);
}

pub fn ResetResult(comptime Node: type) type {
    return Result(Node, .reset);
}

pub fn resetOperation(operation: anytype) ResetResult(@TypeOf(operation.*)) {
    return visit(operation, .reset);
}

pub fn cleanupOperation(operation: anytype) DeinitResult(@TypeOf(operation.*)) {
    return visit(operation, .deinit);
}

fn TupleVisit(comptime Ops: type, comptime hook: Hook) type {
    const by_ref = @typeInfo(Ops) == .pointer;
    const Tuple = if (by_ref) @typeInfo(Ops).pointer.child else Ops;
    const fields = @typeInfo(Tuple).@"struct".field_types;
    var children: [fields.len]type = undefined;
    for (fields, 0..) |Field, i| children[i] = if (by_ref) Field else @typeInfo(Field).pointer.child;
    const types = children;
    return Visit(Ops, hook, &types, struct {
        fn at(ops: Ops, comptime i: usize) ?*types[i] {
            return if (by_ref) &ops[i] else ops[i];
        }
    }.at);
}

pub fn DeinitAllResult(comptime Ops: type) type {
    return TupleVisit(Ops, .deinit).Result;
}

pub fn ResetAllResult(comptime Ops: type) type {
    return TupleVisit(Ops, .reset).Result;
}

/// Takes a tuple of pointers or a pointer to a tuple of operations.
pub fn cleanupOperations(operations: anytype) DeinitAllResult(@TypeOf(operations)) {
    return TupleVisit(@TypeOf(operations), .deinit).run(operations);
}

pub fn resetOperations(operations: anytype) ResetAllResult(@TypeOf(operations)) {
    return TupleVisit(@TypeOf(operations), .reset).run(operations);
}

/// Consumers own the connected cleanup operation until its receiver fires.
/// The receiver type fixes the resume method at compile time. No state or
/// receiver is stored for synchronous hooks.
pub fn Cleanup(comptime Node: type, comptime Owner: type, comptime done: fn (*Owner) void) type {
    return Driver(Node, .deinit, Owner, done);
}

pub fn Driver(comptime Node: type, comptime hook: Hook, comptime Owner: type, comptime done: fn (*Owner) void) type {
    return struct {
        work: Consume(Result(Node, hook), Owner, done) = .{},
        pub fn start(self: *@This(), node: *Node, owner: *Owner) void {
            self.work.start(visit(node, hook), owner);
        }
    };
}

pub fn Consume(comptime S: type, comptime Owner: type, comptime done: fn (*Owner) void) type {
    return struct {
        work: if (S == void) void else contract.ChildOf(S, Target) = undefined,
        const Target = struct {
            owner: *Owner,
            pub fn getEnv(_: @This()) environment.UnstoppableEnv {
                return .{};
            }
            pub fn setValue(self: @This(), value: error{}!Empty) void {
                _ = value catch unreachable;
                done(self.owner);
            }
            pub fn setStopped(_: @This()) void {
                unreachable;
            }
        };
        pub fn start(self: *@This(), sender: S, owner: *Owner) void {
            if (S == void) return done(owner);
            receiver.connectChild(&self.work, sender, Target{ .owner = owner });
            self.work.start();
        }
    };
}

/// A destructive slot may keep a copy only when connecting this value
/// transfers no resources. A variant owns just its active alternative.
pub fn transfersResources(sender: anytype) bool {
    const T = @TypeOf(sender);
    if (comptime !sender_protocol.senderNeedsDiscard(T)) return false;
    if (comptime sender_protocol.isFacade(T)) return transfersResources(sender.inner);
    if (comptime sender_protocol.hasQuery(T, "transfersResources")) return sender.transfersResources();
    if (comptime sender_protocol.hasRelease(T, "discard") or sender_protocol.hasRelease(T, "deinit")) return true;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (comptime sender_protocol.isSender(Field) or isSenderContainer(Field)) {
            if (transfersResources(@field(sender, name))) return true;
        }
    }
    return false;
}

/// Release any pre-connect resources held by an unconnected sender (or sender
/// container / deferred expression). Comptime no-op for plain senders.
pub fn discardSender(sender_ptr: anytype) void {
    const T = @typeInfo(@TypeOf(sender_ptr)).pointer.child;
    if (comptime !sender_protocol.senderNeedsDiscard(T)) return;
    if (comptime sender_protocol.isFacade(T)) {
        discardSender(&sender_ptr.inner);
        return;
    }
    if (comptime sender_protocol.hasRelease(T, "discard")) {
        sender_ptr.discard();
        return;
    }
    if (comptime sender_protocol.isSender(T) and sender_protocol.hasRelease(T, "deinit")) {
        sender_ptr.deinit();
        return;
    }
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (comptime sender_protocol.isSender(Field) or isSenderContainer(Field)) {
            discardSender(&@field(sender_ptr, name));
        }
    }
}

/// Run action(context) at final cleanup, even for an unstarted connection.
/// The caller owns the storage and keeps it stable until cleanup finishes.
/// Discarding an unconnected sender does not run the action. Pair with a
/// concrete letValue body to retire the body before invoking the action.
pub fn onDeinit(context: anytype, comptime action: anytype) OnDeinit(action) {
    return .{ .inner = .{ .context = context } };
}

pub fn OnDeinit(comptime action: anytype) type {
    const info = @typeInfo(@TypeOf(action));
    if (info != .@"fn" or info.@"fn".param_types.len != 1 or info.@"fn".is_generic or
        @typeInfo(info.@"fn".param_types[0].?) != .pointer)
        @compileError("zigexec.execution.cleanup.onDeinit: expected a function taking one context pointer");
    const Context = info.@"fn".param_types[0].?;
    const Return = info.@"fn".return_type.?;
    return fluent.Sender(struct {
        context: Context,
        pub const Values = Empty;
        pub const __zigexec_sync_cleanup = Return == void;
        pub const CompletionBehavior = struct {
            pub const value = @import("../protocol/completion_behavior.zig").Direct;
            pub const err = .never;
            pub const stopped = .never;
        };
        pub fn Operation(comptime R: type) type {
            return struct {
                context: Context,
                target: receiver.Receiver(Empty, R),
                pub fn start(self: *@This()) void {
                    self.target.setValue(Empty{});
                }
                pub fn deinit(self: *@This()) Return {
                    return action(self.context);
                }
            };
        }
        pub fn connectInto(self: @This(), out: anytype, target: anytype) void {
            out.* = .{ .context = self.context, .target = .init(target) };
        }
    });
}
