const traits = @import("value_traits.zig");

/// Owning outcomes use a mutable slot so a consuming edge can run move().
/// Readers of plain values keep the existing const-reference fast path.
pub fn ValueRef(comptime Values: type) type {
    return if (traits.containsOwned(Values)) *Values else *const Values;
}

pub fn Completion(comptime Values: type) type {
    return union(enum) {
        value: Values,
        err: anyerror,
        stopped,

        pub fn discardValue(self: *@This()) void {
            if (comptime traits.containsOwned(Values)) {
                if (self.* == .value) traits.discardOwned(&self.value);
            }
        }
    };
}

/// Borrowed completion. Success storage belongs to an operation in the scope;
/// error and stopped carry no borrowed payload.
pub fn CompletionRef(comptime Values: type) type {
    return union(enum) {
        value: ValueRef(Values),
        err: anyerror,
        stopped,

        pub fn discardValue(self: *const @This()) void {
            if (comptime traits.containsOwned(Values)) {
                if (self.* == .value) traits.discardOwned(self.value);
            }
        }
    };
}
