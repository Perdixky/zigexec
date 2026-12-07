//! Method forms of the sequence algorithms. Each returns the free function's exact type.
const seq = @import("root.zig");

pub fn Methods(comptime Source: type) type {
    return struct {
        pub fn TransformEach(comptime Adaptor: type) type {
            return seq.TransformEach(Source, Adaptor);
        }
        pub fn transformEach(source: Source, adaptor: anytype) TransformEach(@TypeOf(adaptor)) {
            return seq.transformEach(source, adaptor);
        }

        pub const IgnoreAllValues = seq.IgnoreAllValues(Source);
        pub fn ignoreAllValues(source: Source) IgnoreAllValues {
            return seq.ignoreAllValues(source);
        }
    };
}
