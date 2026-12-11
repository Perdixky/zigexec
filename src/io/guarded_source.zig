//! Pin a resource through the source, all deliveries, and sink finalization.
const res = @import("resource.zig");
const fluent = @import("../execution/sender.zig");

pub fn Guarded(comptime Source: type) type {
    return struct {
        source: Source,
        control: ?*res.Control,
        pub const Item = Source.Item;

        pub fn Feed(comptime Consumer: type) type {
            const Child = @TypeOf(@as(Source, undefined).feed(@as(Consumer, undefined)));
            return fluent.Sender(res.Guard(Child));
        }
        pub fn feed(self: @This(), consumer: anytype) Feed(@TypeOf(consumer)) {
            return res.guard(self.control, self.source.feed(consumer));
        }
    };
}
