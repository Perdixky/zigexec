//! Guarantees are relative to start(). A query with E = void must hold in
//! every environment. Only reachable completion paths participate in a join.
const Empty = struct {};
pub const Channel = enum { value, err, stopped };

pub fn CompletionBehaviorOf(comptime S: type) type {
    if (!@hasDecl(S, "CompletionBehavior")) return Empty;
    const Behavior = S.CompletionBehavior;
    if (@TypeOf(Behavior) != type or @typeInfo(Behavior) != .@"struct")
        @compileError("zigexec: CompletionBehavior must be a struct namespace");
    return Behavior;
}

fn declared(comptime B: type, comptime name: []const u8) bool {
    if (@hasDecl(B, name)) return true;
    if (@hasField(B, name))
        @compileError("zigexec: declare CompletionBehavior." ++ name ++ " as a public constant or function");
    return false;
}

fn property(comptime B: type, comptime E: type, comptime name: []const u8, comptime T: type, comptime fallback: T) T {
    if (!declared(B, name)) return fallback;
    const value = @field(B, name);
    return if (@typeInfo(@TypeOf(value)) == .@"fn") value(E) else value;
}

/// A namespace, not an eagerly computed record. In particular, asking whether
/// an error is possible must not evaluate timing or affinity.
pub fn ChannelOf(comptime S: type, comptime E: type, comptime which: Channel) type {
    // Composite senders traverse three routes per node, including cleanup probes.
    @setEvalBranchQuota(50_000);
    const B = CompletionBehaviorOf(S);
    const name = @tagName(which);
    const C = blk: {
        if (!declared(B, name)) break :blk Empty;
        const decl = @field(B, name);
        if (@TypeOf(decl) == @TypeOf(.never) and decl == .never) return Never;
        const T = if (@typeInfo(@TypeOf(decl)) == .@"fn") decl(E) else decl;
        if (@TypeOf(T) != type or @typeInfo(T) != .@"struct")
            @compileError("zigexec: CompletionBehavior." ++ name ++ " must be .never or a struct namespace");
        break :blk T;
    };
    if (!property(C, E, "reachable", bool, true)) return Never;
    return struct {
        pub const reachable = true;
        pub const timing = property(if (declared(C, "timing")) C else B, E, "timing", Timing, .unknown);
        pub const affinity = property(if (declared(C, "affinity")) C else B, E, "affinity", Affinity, .unknown);
        // A known tail call cannot pump a nested event loop after delivery.
        pub const __zigexec_tail = property(if (declared(C, "__zigexec_tail")) C else B, E, "__zigexec_tail", bool, false);
    };
}

pub fn timing(comptime S: type, comptime E: type) Timing {
    return comptime All(S, E).timing;
}

pub fn affinity(comptime S: type, comptime E: type) Affinity {
    return comptime All(S, E).affinity;
}

pub fn topology(comptime S: type, comptime E: type) Topology {
    return comptime property(CompletionBehaviorOf(S), E, "topology", Topology, .static);
}

pub const Timing = enum {
    unknown,
    /// Completion happens-before start returns, possibly on another thread.
    synchronous,
    /// No completion on the calling thread before start returns. Another
    /// thread may already have delivered the result at that point.
    asynchronous,
    /// No thread can deliver the result until after start has returned.
    deferred,

    pub fn orInline(self: Timing) Timing {
        return merge(self, .synchronous);
    }

    fn merge(a: Timing, b: Timing) Timing {
        if (a == b) return a;
        if (a == .unknown or b == .unknown or a == .synchronous or b == .synchronous) return .unknown;
        return .asynchronous;
    }

    /// A success chain with immediate forwarding on error or stop. Other
    /// algorithms must model their own exits, handoffs and cleanup.
    pub fn chain(comptime inputs: []const type, comptime E: type) Timing {
        comptime {
            var prefix = Direct;
            var exits = Never;
            for (inputs) |S| {
                for (.{ Channel.err, Channel.stopped }) |ch|
                    exits = Either(exits, Follow(prefix, ChannelOf(S, E, ch)));
                prefix = Follow(prefix, ChannelOf(S, E, .value));
                if (!prefix.reachable) break;
            }
            return Either(exits, prefix).timing;
        }
    }

    pub fn common(comptime inputs: []const type, comptime E: type) Timing {
        return comptime Alternatives(inputs, E, null).timing;
    }
};

pub const Affinity = enum {
    unknown,
    /// Delivery stays on the thread that called start.
    same_thread,
    /// Delivery stays in the starting execution context, possibly on a different worker.
    same_context,

    pub fn common(comptime inputs: []const type, comptime E: type) Affinity {
        return comptime Alternatives(inputs, E, null).affinity;
    }
};

/// A fixed fan-out may still run concurrently. Each child of a dynamic
/// scope can independently have a static topology.
pub const Topology = enum {
    static,
    dynamic,

    pub fn combine(comptime inputs: []const type, comptime E: type) Topology {
        comptime {
            for (inputs) |S| if (topology(S, E) == .dynamic) return .dynamic;
            return .static;
        }
    }
};

pub const Never = struct {
    pub const reachable = false;
    pub const timing: Timing = .unknown;
    pub const affinity: Affinity = .unknown;
    pub const __zigexec_tail = false;
};

pub const Unknown = struct {
    pub const reachable = true;
    pub const timing: Timing = .unknown;
    pub const affinity: Affinity = .unknown;
    pub const __zigexec_tail = false;
};

pub const Direct = struct {
    pub const reachable = true;
    pub const timing: Timing = .synchronous;
    pub const affinity: Affinity = .same_thread;
    pub const __zigexec_tail = true;
};

pub fn All(comptime S: type, comptime E: type) type {
    return Either(ChannelOf(S, E, .value), Either(ChannelOf(S, E, .err), ChannelOf(S, E, .stopped)));
}

pub fn Alternatives(comptime inputs: []const type, comptime E: type, comptime ch: ?Channel) type {
    var result = Never;
    for (inputs) |S| result = Either(result, if (ch) |k| ChannelOf(S, E, k) else All(S, E));
    return result;
}

fn commonAffinity(comptime A: type, comptime B: type) Affinity {
    if (A.affinity == B.affinity) return A.affinity;
    if (A.affinity == .unknown or B.affinity == .unknown) return .unknown;
    const thread = if (A.affinity == .same_thread) A else B;
    return if (thread.timing == .synchronous) .same_context else .unknown;
}

/// Either route can deliver this channel. Unreachable routes are neutral.
pub fn Either(comptime A: type, comptime B: type) type {
    if (!A.reachable) return B;
    if (!B.reachable or A == B) return A;
    return struct {
        pub const reachable = true;
        pub const timing = Timing.merge(A.timing, B.timing);
        pub const affinity = commonAffinity(A, B);
        pub const __zigexec_tail = A.__zigexec_tail and B.__zigexec_tail;
    };
}

/// B starts in A's callback. A worker can deliver before start returns and
/// hop back to the caller. A synchronous predecessor can also pump work
/// after B.start(), unless it hands off in tail position.
pub fn Follow(comptime A: type, comptime B: type) type {
    if (!A.reachable or !B.reachable) return Never;
    if (A == Direct) return B;
    if (B == Direct) return A;
    return struct {
        pub const reachable = true;
        pub const timing: Timing = switch (A.timing) {
            .synchronous => switch (B.timing) {
                .synchronous => .synchronous,
                .unknown => .unknown,
                .asynchronous, .deferred => if (A.__zigexec_tail and A.affinity == .same_thread) .asynchronous else .unknown,
            },
            .asynchronous, .deferred => if (B.affinity == .same_thread) .asynchronous else .unknown,
            .unknown => .unknown,
        };
        pub const affinity = commonAffinity(A, B);
        pub const __zigexec_tail = A.__zigexec_tail and B.__zigexec_tail;
    };
}

/// Suspension can change both delivery properties, but cannot create a result.
pub fn SuspendPath(comptime P: type) type {
    return if (P.reachable) Unknown else Never;
}

pub fn Routes(comptime route: fn (comptime type, comptime Channel) type, comptime topo: anytype) type {
    return struct {
        pub fn value(comptime E: type) type {
            return route(E, .value);
        }
        pub fn err(comptime E: type) type {
            return route(E, .err);
        }
        pub fn stopped(comptime E: type) type {
            return route(E, .stopped);
        }
        pub const topology = topo;
    };
}

pub fn isInline(comptime S: type, comptime E: type) bool {
    return comptime affinity(S, E) == .same_thread and timing(S, E) == .synchronous;
}

pub fn preservesContext(comptime S: type, comptime E: type) bool {
    return comptime switch (affinity(S, E)) {
        .same_context => true,
        .same_thread => timing(S, E) == .synchronous,
        .unknown => false,
    };
}

fn QueryResult(comptime query: anytype) type {
    return @typeInfo(@TypeOf(query)).@"fn".return_type.?;
}

pub fn bind(comptime query: anytype, comptime input: anytype) fn (comptime type) QueryResult(query) {
    return struct {
        fn get(comptime E: type) QueryResult(query) {
            return query(input, E);
        }
    }.get;
}
