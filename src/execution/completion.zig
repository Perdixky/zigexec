const traits = @import("value_traits.zig");

pub fn Completion(comptime Values: type) type {
    return union(enum) {
        value: Values,
        err: anyerror,
        stopped,

        pub fn discardValue(self: *const @This()) void {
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
        value: *const Values,
        err: anyerror,
        stopped,

        pub fn discardValue(self: *const @This()) void {
            if (comptime traits.containsOwned(Values)) {
                if (self.* == .value) traits.discardOwned(self.value);
            }
        }
    };
}
