/// Adapt a comptime business function to a stateless callback type. Generic
/// functions retain their identity and specialize from upstream argument types.
pub fn Fn(comptime function: anytype) type {
    return struct {
        pub const __zigexec_function = function;
        pub const __zigexec_prefix = @Tuple(&.{});
        pub fn __zigexec_call_tuple(_: @This(), args: anytype) @TypeOf(@call(.auto, function, args)) {
            return @call(.auto, function, args);
        }
    };
}
