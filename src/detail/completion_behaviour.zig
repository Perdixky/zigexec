//! Compile-time guarantees for every completion path, including errors and stop.
pub const Timing = enum {
    unknown,
    /// Completion happens-before start returns, possibly on another thread.
    synchronous,
    /// No completion on the calling thread before start returns. Another
    /// thread may already have delivered the result at that point.
    asynchronous,
    /// No thread can deliver the result until after start has returned.
    deferred,

    fn common(a: Timing, b: Timing) Timing {
        if (a == b) return a;
        if ((a == .deferred and b == .asynchronous) or (b == .deferred and a == .asynchronous)) return .asynchronous;
        return .unknown;
    }
};

pub const Affinity = enum {
    unknown,
    /// Delivery stays on the thread that called start.
    same_thread,
    /// Delivery stays in the starting execution context, possibly on a different worker.
    same_context,
};

/// Describes the child structure at this layer. A fixed fan-out can run
/// concurrently. A dynamic scope can contain arbitrarily many static loops.
pub const Topology = enum { static, dynamic };

pub const CompletionBehaviour = struct {
    timing: Timing = .unknown,
    affinity: Affinity = .unknown,
    topology: Topology = .static,

    // Shorthand for common guarantees, including existing sender declarations.
    pub const unknown: CompletionBehaviour = .{};
    pub const synchronous: CompletionBehaviour = .{ .timing = .synchronous };
    pub const asynchronous: CompletionBehaviour = .{ .timing = .asynchronous };
    pub const inline_completion: CompletionBehaviour = .{ .timing = .synchronous, .affinity = .same_thread };

    pub fn isSynchronous(self: CompletionBehaviour) bool {
        return self.timing == .synchronous;
    }

    pub fn isInline(self: CompletionBehaviour) bool {
        return self.isSynchronous() and self.affinity == .same_thread;
    }

    pub fn preservesContext(self: CompletionBehaviour) bool {
        return self.isInline() or self.affinity == .same_context;
    }

    /// Alternate paths retain each independent guarantee they share.
    pub fn common(a: CompletionBehaviour, b: CompletionBehaviour) CompletionBehaviour {
        return .{
            .timing = a.timing.common(b.timing),
            .affinity = if (a.affinity == b.affinity)
                a.affinity
            else if (a.preservesContext() and b.preservesContext())
                .same_context
            else
                .unknown,
            .topology = if (a.topology == .dynamic or b.topology == .dynamic) .dynamic else .static,
        };
    }

    /// Stages may be skipped on error or stop. Even two asynchronous hops
    /// can return to the calling thread before the first start returns.
    pub fn followedBy(a: CompletionBehaviour, b: CompletionBehaviour) CompletionBehaviour {
        var result = a.common(b);
        if (!result.isSynchronous()) result.timing = .unknown;
        return result;
    }

    pub fn afterCleanup(self: CompletionBehaviour) CompletionBehaviour {
        return .{ .topology = self.topology };
    }
};

/// E is the receiver's environment type. Use void for a guarantee that
/// holds in every environment, e.g. when choosing an adaptor's return type.
pub fn getCompletionBehaviour(comptime S: type, comptime E: type) CompletionBehaviour {
    const I = if (@typeInfo(S) == .@"struct" and @hasDecl(S, "__zigexec_facade")) S.Implementation else S;
    if (@hasDecl(I, "getCompletionBehaviour")) return comptime I.getCompletionBehaviour(E);
    if (@hasDecl(I, "completion_behaviour")) return I.completion_behaviour;
    return .{};
}

/// Used by adaptors that deliver directly from their input's receiver.
pub fn forward(comptime S: type) fn (comptime type) CompletionBehaviour {
    return struct {
        fn query(comptime E: type) CompletionBehaviour {
            return getCompletionBehaviour(S, E);
        }
    }.query;
}

pub fn chain(comptime inputs: []const type, comptime E: type) CompletionBehaviour {
    comptime {
        if (inputs.len == 0) return .inline_completion;
        var result = getCompletionBehaviour(inputs[0], E);
        for (inputs[1..]) |S| result = result.followedBy(getCompletionBehaviour(S, E));
        return result;
    }
}
