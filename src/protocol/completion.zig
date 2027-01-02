const traits = @import("ownership.zig");
const ownership = @import("../execution/ownership.zig");

pub fn Completion(comptime Values: type) type {
    return union(enum) {
        value: Values,
        err: anyerror,
        stopped,

        pub fn discardValue(self: *@This()) void {
            if (comptime traits.containsOwned(Values)) {
                if (self.* == .value) ownership.discardOwned(&self.value);
            }
        }
    };
}
