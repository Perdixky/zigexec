const types = @import("../types.zig");
const behavior = @import("../protocol/completion_behavior.zig");
const sender_contract = @import("../protocol/sender.zig");
const asSender = @import("../execution/sender.zig").asSender;
const syncWait = @import("../consumers/sync_wait.zig").syncWait;
const WriteEnv = types.WriteEnv;
const Unstoppable = types.Unstoppable;
const On = types.On;
const Affine = types.Affine;
const ScheduleFrom = types.ScheduleFrom;
const StoppedAsOptional = types.StoppedAsOptional;
const StoppedAsError = types.StoppedAsError;
const IntoVariant = types.IntoVariant;
const WhenAllWithVariant = types.WhenAllWithVariant;

pub fn writeEnv(input: anytype, properties: anytype) WriteEnv(@TypeOf(input), @TypeOf(properties)) {
    return .{ .inner = .{ .sender = input, .properties = properties } };
}
pub fn unstoppable(input: anytype) Unstoppable(@TypeOf(input)) {
    return writeEnv(input, @import("write_env.zig").Shield{});
}
pub fn on(scheduler: anytype, input: anytype) On(@TypeOf(scheduler), @TypeOf(input)) {
    return .{ .inner = .{ .sender = asSender(@import("starts_on.zig").startsOn(scheduler, input)) } };
}
/// The closure form of on. No new operation kind is needed for this form.
pub fn onWith(input: anytype, scheduler: anytype, expression: anytype) types.OnWith(@TypeOf(input), @TypeOf(scheduler), @TypeOf(expression)) {
    const back = @import("../detail/scheduled.zig").getCompletionScheduler(input);
    return expression.call(scheduleFrom(scheduler, input)).continuesOn(back);
}
pub fn affine(input: anytype) Affine(@TypeOf(input)) {
    if (comptime behavior.preservesContext(@TypeOf(input), void)) return asSender(input);
    return .{ .inner = .{ .sender = input } };
}
pub fn scheduleFrom(scheduler: anytype, input: anytype) ScheduleFrom(@TypeOf(scheduler), @TypeOf(input)) {
    return asSender(@import("continues_on.zig").continuesOn(input, scheduler));
}
pub fn stoppedAsOptional(input: anytype) StoppedAsOptional(@TypeOf(input)) {
    return .{ .inner = .{ .sender = input, .err = {} } };
}
pub fn stoppedAsError(input: anytype, err: anyerror) StoppedAsError(@TypeOf(input)) {
    return .{ .inner = .{ .sender = input, .err = err } };
}
pub fn intoVariant(input: anytype) IntoVariant(@TypeOf(input)) {
    return .{ .inner = .{ .sender = input, .err = {} } };
}
/// Join at least two senders, keeping each success tuple in its own variant.
pub fn whenAllWithVariant(inputs: anytype) WhenAllWithVariant(@typeInfo(@TypeOf(inputs)).@"struct".field_types) {
    const Result = WhenAllWithVariant(@typeInfo(@TypeOf(inputs)).@"struct".field_types);
    var children: @FieldType(Result.Implementation, "senders") = undefined;
    inline for (inputs, 0..) |input, i| children[i] = intoVariant(input);
    return asSender(@import("when_all.zig").whenAll(children));
}
pub fn syncWaitWithVariant(input: anytype, env: anytype) anyerror!?sender_contract.ValueOf(IntoVariant(@TypeOf(input))) {
    const result = try syncWait(intoVariant(input), env) orelse return null;
    return result[0];
}
